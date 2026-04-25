"""
Multi-Cloud DR System — Health Service
Continuously monitors both AWS and Azure endpoints.
Triggers failover logic when primary (AWS) becomes unhealthy.
"""

import os
import time
import asyncio
import logging
from datetime import datetime, timezone
from typing import Dict, List, Optional
from enum import Enum

import httpx
import redis
import psycopg2
from fastapi import FastAPI
from fastapi.responses import JSONResponse
from pydantic import BaseModel
import uvicorn

# ─────────────────────────────────────────────
# CONFIGURATION
# ─────────────────────────────────────────────
logging.basicConfig(
    level=getattr(logging, os.getenv("LOG_LEVEL", "INFO")),
    format="%(asctime)s | %(levelname)s | %(name)s | %(message)s",
)
logger = logging.getLogger("health-service")

CONFIG = {
    "aws_primary_url":      os.getenv("AWS_PRIMARY_URL", "http://api-service:8000"),
    "azure_secondary_url":  os.getenv("AZURE_SECONDARY_URL", "http://api-service-secondary:8000"),
    "check_interval":       int(os.getenv("CHECK_INTERVAL", "30")),
    "failure_threshold":    int(os.getenv("FAILURE_THRESHOLD", "3")),
    "recovery_threshold":   int(os.getenv("RECOVERY_THRESHOLD", "2")),
    "timeout_seconds":      int(os.getenv("TIMEOUT_SECONDS", "10")),
    "db_host":              os.getenv("DB_HOST", "localhost"),
    "db_user":              os.getenv("DB_USER", "mcdr_admin"),
    "db_password":          os.getenv("DB_PASSWORD", ""),
    "db_name":              os.getenv("DB_NAME", "mcdr_db"),
    "redis_host":           os.getenv("REDIS_HOST", "localhost"),
    "redis_password":       os.getenv("REDIS_PASSWORD", ""),
    "alert_email":          os.getenv("ALERT_EMAIL", "admin@yourdomain.com"),
}


# ─────────────────────────────────────────────
# ENUMS & MODELS
# ─────────────────────────────────────────────
class CloudStatus(str, Enum):
    HEALTHY   = "healthy"
    DEGRADED  = "degraded"
    UNHEALTHY = "unhealthy"
    UNKNOWN   = "unknown"


class EndpointStatus(BaseModel):
    cloud:          str
    url:            str
    status:         CloudStatus
    response_time:  Optional[float]
    last_checked:   str
    failure_count:  int
    http_code:      Optional[int]
    error:          Optional[str]


class SystemHealthResponse(BaseModel):
    overall_status:   str
    active_cloud:     str
    failover_active:  bool
    timestamp:        str
    uptime_seconds:   float
    endpoints:        Dict[str, EndpointStatus]
    check_count:      int


# ─────────────────────────────────────────────
# IN-MEMORY STATE
# ─────────────────────────────────────────────
_state = {
    "aws": {
        "status": CloudStatus.UNKNOWN,
        "failure_count": 0,
        "success_count": 0,
        "last_checked": None,
        "response_time": None,
        "http_code": None,
        "error": None,
    },
    "azure": {
        "status": CloudStatus.UNKNOWN,
        "failure_count": 0,
        "success_count": 0,
        "last_checked": None,
        "response_time": None,
        "http_code": None,
        "error": None,
    },
    "failover_active": False,
    "active_cloud": "aws",
    "check_count": 0,
    "start_time": time.time(),
}


# ─────────────────────────────────────────────
# HEALTH CHECK LOGIC
# ─────────────────────────────────────────────
async def check_endpoint(cloud: str, url: str) -> Dict:
    """Perform a health check on a single endpoint."""
    start = time.time()
    try:
        async with httpx.AsyncClient(timeout=CONFIG["timeout_seconds"]) as client:
            response = await client.get(f"{url}/health")
            elapsed = round((time.time() - start) * 1000, 2)

            if response.status_code == 200:
                return {
                    "status": CloudStatus.HEALTHY,
                    "response_time": elapsed,
                    "http_code": response.status_code,
                    "error": None,
                }
            else:
                return {
                    "status": CloudStatus.DEGRADED,
                    "response_time": elapsed,
                    "http_code": response.status_code,
                    "error": f"Non-200 response: {response.status_code}",
                }

    except httpx.TimeoutException:
        return {
            "status": CloudStatus.UNHEALTHY,
            "response_time": None,
            "http_code": None,
            "error": f"Timeout after {CONFIG['timeout_seconds']}s",
        }
    except Exception as e:
        return {
            "status": CloudStatus.UNHEALTHY,
            "response_time": None,
            "http_code": None,
            "error": str(e),
        }


def should_failover() -> bool:
    """Determine if failover should be triggered."""
    aws = _state["aws"]
    azure = _state["azure"]
    return (
        aws["failure_count"] >= CONFIG["failure_threshold"]
        and aws["status"] == CloudStatus.UNHEALTHY
        and azure["status"] in (CloudStatus.HEALTHY, CloudStatus.UNKNOWN)
        and not _state["failover_active"]
    )


def should_failback() -> bool:
    """Determine if traffic should switch back to AWS."""
    aws = _state["aws"]
    return (
        _state["failover_active"]
        and aws["success_count"] >= CONFIG["recovery_threshold"]
        and aws["status"] == CloudStatus.HEALTHY
    )


def record_failover_event(direction: str, reason: str):
    """Record failover event to database."""
    try:
        conn = psycopg2.connect(
            host=CONFIG["db_host"],
            user=CONFIG["db_user"],
            password=CONFIG["db_password"],
            dbname=CONFIG["db_name"],
            connect_timeout=5
        )
        with conn.cursor() as cur:
            cur.execute("""
                CREATE TABLE IF NOT EXISTS failover_events (
                    id SERIAL PRIMARY KEY,
                    direction VARCHAR(20),
                    reason TEXT,
                    triggered_at TIMESTAMPTZ DEFAULT NOW()
                )
            """)
            cur.execute(
                "INSERT INTO failover_events (direction, reason) VALUES (%s, %s)",
                (direction, reason)
            )
        conn.commit()
        conn.close()
    except Exception as e:
        logger.error(f"Failed to record failover event: {e}")


async def monitoring_loop():
    """Background task: continuously monitor both clouds."""
    logger.info("🔍 Health monitoring loop started")

    while True:
        try:
            # Check both clouds concurrently
            aws_result, azure_result = await asyncio.gather(
                check_endpoint("aws",   CONFIG["aws_primary_url"]),
                check_endpoint("azure", CONFIG["azure_secondary_url"]),
                return_exceptions=True
            )

            now = datetime.now(timezone.utc).isoformat()
            _state["check_count"] += 1

            # Update AWS state
            prev_aws_status = _state["aws"]["status"]
            _state["aws"].update({**aws_result, "last_checked": now})
            if aws_result["status"] == CloudStatus.HEALTHY:
                _state["aws"]["failure_count"] = 0
                _state["aws"]["success_count"] = _state["aws"].get("success_count", 0) + 1
            else:
                _state["aws"]["failure_count"] = _state["aws"].get("failure_count", 0) + 1
                _state["aws"]["success_count"] = 0

            # Update Azure state
            _state["azure"].update({**azure_result, "last_checked": now})
            if azure_result["status"] == CloudStatus.HEALTHY:
                _state["azure"]["failure_count"] = 0
            else:
                _state["azure"]["failure_count"] = _state["azure"].get("failure_count", 0) + 1

            # Log status changes
            if _state["aws"]["status"] != prev_aws_status:
                logger.warning(
                    f"⚠️  AWS status changed: {prev_aws_status} → {_state['aws']['status']} "
                    f"(failures: {_state['aws']['failure_count']})"
                )

            # Check for failover trigger
            if should_failover():
                logger.critical("🚨 FAILOVER TRIGGERED: AWS is unhealthy, switching to Azure!")
                _state["failover_active"] = True
                _state["active_cloud"]    = "azure"
                reason = f"AWS failed {_state['aws']['failure_count']} consecutive checks"
                record_failover_event("aws→azure", reason)
                # In production: call Route53/DNS update API here

            # Check for failback
            elif should_failback():
                logger.info("✅ FAILBACK: AWS has recovered, switching traffic back")
                _state["failover_active"] = False
                _state["active_cloud"]    = "aws"
                record_failover_event("azure→aws", "AWS health restored")

            # Periodic log
            if _state["check_count"] % 10 == 0:
                logger.info(
                    f"[Check #{_state['check_count']}] "
                    f"AWS={_state['aws']['status']} | "
                    f"Azure={_state['azure']['status']} | "
                    f"Active={_state['active_cloud']} | "
                    f"Failover={_state['failover_active']}"
                )

        except Exception as e:
            logger.error(f"Monitoring loop error: {e}")

        await asyncio.sleep(CONFIG["check_interval"])


# ─────────────────────────────────────────────
# FASTAPI APP
# ─────────────────────────────────────────────
from contextlib import asynccontextmanager

@asynccontextmanager
async def lifespan(app: FastAPI):
    task = asyncio.create_task(monitoring_loop())
    yield
    task.cancel()


app = FastAPI(
    title="Multi-Cloud DR — Health Service",
    description="Cross-cloud health monitoring and failover orchestrator",
    version="1.0.0",
    lifespan=lifespan,
)


@app.get("/health", tags=["Health"])
async def health():
    return {"status": "healthy", "service": "health-service"}


@app.get("/status", response_model=SystemHealthResponse, tags=["Status"])
async def system_status():
    """Full system health status across all clouds."""
    aws_state   = _state["aws"]
    azure_state = _state["azure"]

    overall = "healthy"
    if _state["failover_active"]:
        overall = "failover_active"
    elif aws_state["status"] == CloudStatus.UNHEALTHY:
        overall = "degraded"

    return SystemHealthResponse(
        overall_status  = overall,
        active_cloud    = _state["active_cloud"],
        failover_active = _state["failover_active"],
        timestamp       = datetime.now(timezone.utc).isoformat(),
        uptime_seconds  = round(time.time() - _state["start_time"], 2),
        check_count     = _state["check_count"],
        endpoints={
            "aws": EndpointStatus(
                cloud          = "aws",
                url            = CONFIG["aws_primary_url"],
                status         = aws_state.get("status", CloudStatus.UNKNOWN),
                response_time  = aws_state.get("response_time"),
                last_checked   = aws_state.get("last_checked") or "never",
                failure_count  = aws_state.get("failure_count", 0),
                http_code      = aws_state.get("http_code"),
                error          = aws_state.get("error"),
            ),
            "azure": EndpointStatus(
                cloud          = "azure",
                url            = CONFIG["azure_secondary_url"],
                status         = azure_state.get("status", CloudStatus.UNKNOWN),
                response_time  = azure_state.get("response_time"),
                last_checked   = azure_state.get("last_checked") or "never",
                failure_count  = azure_state.get("failure_count", 0),
                http_code      = azure_state.get("http_code"),
                error          = azure_state.get("error"),
            ),
        }
    )


@app.get("/failover/history", tags=["Failover"])
async def failover_history():
    """List recent failover events from database."""
    try:
        conn = psycopg2.connect(
            host=CONFIG["db_host"], user=CONFIG["db_user"],
            password=CONFIG["db_password"], dbname=CONFIG["db_name"],
            connect_timeout=5
        )
        with conn.cursor() as cur:
            cur.execute(
                "SELECT direction, reason, triggered_at FROM failover_events "
                "ORDER BY triggered_at DESC LIMIT 20"
            )
            rows = cur.fetchall()
        conn.close()

        events = [{"direction": r[0], "reason": r[1], "triggered_at": str(r[2])} for r in rows]
        return {"events": events, "count": len(events)}

    except Exception as e:
        return {"events": [], "error": str(e)}


if __name__ == "__main__":
    uvicorn.run("app:app", host="0.0.0.0", port=8001, reload=False)
