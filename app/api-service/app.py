"""
Multi-Cloud DR System — API Service (Primary Microservice)
FastAPI-based REST API with health checks, PostgreSQL integration,
and cloud-aware responses for multi-cloud deployment.
"""

import os
import time
import uuid
import logging
from datetime import datetime, timezone
from contextlib import asynccontextmanager
from typing import Optional, Dict, Any

import psycopg2
import redis
from fastapi import FastAPI, HTTPException, Request, status
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import JSONResponse
from pydantic import BaseModel
import uvicorn

# ─────────────────────────────────────────────
# CONFIGURATION
# ─────────────────────────────────────────────
logging.basicConfig(
    level=getattr(logging, os.getenv("LOG_LEVEL", "INFO")),
    format="%(asctime)s | %(levelname)s | %(name)s | %(message)s",
    datefmt="%Y-%m-%dT%H:%M:%S"
)
logger = logging.getLogger("api-service")

CONFIG = {
    "cloud_provider":  os.getenv("CLOUD_PROVIDER", "aws"),
    "app_env":         os.getenv("APP_ENV", "production"),
    "db_host":         os.getenv("DB_HOST", "localhost"),
    "db_port":         int(os.getenv("DB_PORT", "5432")),
    "db_name":         os.getenv("DB_NAME", "mcdr_db"),
    "db_user":         os.getenv("DB_USER", "mcdr_admin"),
    "db_password":     os.getenv("DB_PASSWORD", ""),
    "redis_host":      os.getenv("REDIS_HOST", "localhost"),
    "redis_port":      int(os.getenv("REDIS_PORT", "6379")),
    "redis_password":  os.getenv("REDIS_PASSWORD", ""),
    "secret_key":      os.getenv("SECRET_KEY", "change-me-in-production"),
    "service_version": "1.0.0",
}

# Global connection pool
db_conn: Optional[psycopg2.extensions.connection] = None
redis_client: Optional[redis.Redis] = None

# ─────────────────────────────────────────────
# DATABASE & CACHE UTILITIES
# ─────────────────────────────────────────────
def get_db_connection():
    """Establish or return existing PostgreSQL connection."""
    global db_conn
    try:
        if db_conn is None or db_conn.closed:
            db_conn = psycopg2.connect(
                host=CONFIG["db_host"],
                port=CONFIG["db_port"],
                dbname=CONFIG["db_name"],
                user=CONFIG["db_user"],
                password=CONFIG["db_password"],
                connect_timeout=5,
                application_name="mcdr-api-service"
            )
            db_conn.autocommit = True
            logger.info(f"Connected to PostgreSQL at {CONFIG['db_host']}")
    except Exception as e:
        logger.error(f"DB connection failed: {e}")
        db_conn = None
    return db_conn


def get_redis_client():
    """Establish or return existing Redis connection."""
    global redis_client
    try:
        if redis_client is None:
            redis_client = redis.Redis(
                host=CONFIG["redis_host"],
                port=CONFIG["redis_port"],
                password=CONFIG["redis_password"] or None,
                decode_responses=True,
                socket_connect_timeout=3,
                socket_timeout=3,
            )
            redis_client.ping()
            logger.info(f"Connected to Redis at {CONFIG['redis_host']}")
    except Exception as e:
        logger.warning(f"Redis connection failed: {e}")
        redis_client = None
    return redis_client


def check_db_health() -> Dict[str, Any]:
    """Perform deep DB health check."""
    try:
        conn = get_db_connection()
        if conn is None:
            return {"status": "unhealthy", "error": "Connection failed"}
        with conn.cursor() as cur:
            cur.execute("SELECT version(), pg_postmaster_start_time()::text, now()::text")
            version, start_time, db_time = cur.fetchone()
        return {
            "status": "healthy",
            "version": version.split(" ")[1],
            "uptime_since": start_time,
            "db_time": db_time
        }
    except Exception as e:
        return {"status": "unhealthy", "error": str(e)}


def check_redis_health() -> Dict[str, Any]:
    """Perform Redis health check."""
    try:
        client = get_redis_client()
        if client is None:
            return {"status": "unavailable", "error": "Connection failed"}
        info = client.info("server")
        return {
            "status": "healthy",
            "version": info.get("redis_version"),
            "uptime_seconds": info.get("uptime_in_seconds")
        }
    except Exception as e:
        return {"status": "unhealthy", "error": str(e)}


# ─────────────────────────────────────────────
# PYDANTIC MODELS
# ─────────────────────────────────────────────
class ItemCreate(BaseModel):
    name: str
    description: Optional[str] = None
    value: Optional[float] = None


class Item(ItemCreate):
    id: str
    created_at: str
    updated_at: str


class HealthResponse(BaseModel):
    status: str
    cloud: str
    environment: str
    version: str
    timestamp: str
    hostname: str
    uptime_seconds: float
    checks: Dict[str, Any]


# ─────────────────────────────────────────────
# APPLICATION LIFESPAN
# ─────────────────────────────────────────────
_start_time = time.time()


@asynccontextmanager
async def lifespan(app: FastAPI):
    """Application startup and shutdown lifecycle."""
    logger.info(f"🚀 Starting API Service on {CONFIG['cloud_provider'].upper()}")
    get_db_connection()
    get_redis_client()

    # Create tables if they don't exist
    conn = get_db_connection()
    if conn:
        try:
            with conn.cursor() as cur:
                cur.execute("""
                    CREATE TABLE IF NOT EXISTS items (
                        id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
                        name VARCHAR(255) NOT NULL,
                        description TEXT,
                        value DECIMAL(15,2),
                        created_at TIMESTAMPTZ DEFAULT NOW(),
                        updated_at TIMESTAMPTZ DEFAULT NOW()
                    );
                    CREATE TABLE IF NOT EXISTS audit_log (
                        id SERIAL PRIMARY KEY,
                        action VARCHAR(50),
                        entity_type VARCHAR(50),
                        entity_id UUID,
                        cloud_source VARCHAR(10),
                        timestamp TIMESTAMPTZ DEFAULT NOW()
                    );
                """)
            logger.info("✅ Database tables initialized")
        except Exception as e:
            logger.error(f"Table creation failed: {e}")

    yield

    # Shutdown
    logger.info("Shutting down API Service...")
    if db_conn:
        db_conn.close()


# ─────────────────────────────────────────────
# FASTAPI APP
# ─────────────────────────────────────────────
app = FastAPI(
    title="Multi-Cloud DR — API Service",
    description="Primary microservice with automatic failover support",
    version=CONFIG["service_version"],
    docs_url="/docs" if CONFIG["app_env"] != "production" else None,
    redoc_url="/redoc" if CONFIG["app_env"] != "production" else None,
    lifespan=lifespan,
)

# CORS middleware
app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
)


# Request logging middleware
@app.middleware("http")
async def log_requests(request: Request, call_next):
    start = time.time()
    response = await call_next(request)
    duration_ms = round((time.time() - start) * 1000, 2)
    logger.info(
        f"{request.method} {request.url.path} "
        f"→ {response.status_code} [{duration_ms}ms] "
        f"cloud={CONFIG['cloud_provider']}"
    )
    return response


# ─────────────────────────────────────────────
# HEALTH CHECK ENDPOINT (most critical!)
# ─────────────────────────────────────────────
@app.get("/health", response_model=HealthResponse, tags=["Health"])
async def health_check():
    """
    Deep health check endpoint used by Route 53, load balancers, and
    the failover script to determine if this instance is healthy.

    Returns 200 if all critical dependencies are up, 503 otherwise.
    """
    db_health = check_db_health()
    redis_health = check_redis_health()

    overall_healthy = db_health["status"] == "healthy"

    response = HealthResponse(
        status="healthy" if overall_healthy else "unhealthy",
        cloud=CONFIG["cloud_provider"],
        environment=CONFIG["app_env"],
        version=CONFIG["service_version"],
        timestamp=datetime.now(timezone.utc).isoformat(),
        hostname=os.uname().nodename,
        uptime_seconds=round(time.time() - _start_time, 2),
        checks={
            "database": db_health,
            "cache": redis_health,
            "disk": {"status": "healthy"},  # simplified
        }
    )

    status_code = status.HTTP_200_OK if overall_healthy else status.HTTP_503_SERVICE_UNAVAILABLE
    return JSONResponse(content=response.dict(), status_code=status_code)


@app.get("/health/live", tags=["Health"])
async def liveness():
    """Kubernetes liveness probe — just confirms process is alive."""
    return {"status": "alive", "cloud": CONFIG["cloud_provider"]}


@app.get("/health/ready", tags=["Health"])
async def readiness():
    """Kubernetes readiness probe — confirms app is ready to serve traffic."""
    conn = get_db_connection()
    if conn is None:
        raise HTTPException(status_code=503, detail="Not ready: database unavailable")
    return {"status": "ready", "cloud": CONFIG["cloud_provider"]}


# ─────────────────────────────────────────────
# API ENDPOINTS
# ─────────────────────────────────────────────
@app.get("/", tags=["Info"])
async def root():
    return {
        "service": "Multi-Cloud DR API Service",
        "version": CONFIG["service_version"],
        "cloud": CONFIG["cloud_provider"],
        "environment": CONFIG["app_env"],
        "docs": "/docs",
        "health": "/health",
    }


@app.get("/api/v1/items", tags=["Items"])
async def list_items(skip: int = 0, limit: int = 20):
    """List all items from the database."""
    conn = get_db_connection()
    if not conn:
        raise HTTPException(status_code=503, detail="Database unavailable")

    try:
        with conn.cursor() as cur:
            cur.execute(
                "SELECT id, name, description, value, created_at, updated_at "
                "FROM items ORDER BY created_at DESC LIMIT %s OFFSET %s",
                (limit, skip)
            )
            rows = cur.fetchall()
            items = [
                {
                    "id": str(row[0]), "name": row[1], "description": row[2],
                    "value": float(row[3]) if row[3] else None,
                    "created_at": str(row[4]), "updated_at": str(row[5])
                }
                for row in rows
            ]

        # Cache result
        client = get_redis_client()
        if client:
            client.setex(f"items:list:{skip}:{limit}", 60, str(items))

        return {"items": items, "count": len(items), "cloud": CONFIG["cloud_provider"]}

    except Exception as e:
        logger.error(f"Error listing items: {e}")
        raise HTTPException(status_code=500, detail="Internal server error")


@app.post("/api/v1/items", status_code=status.HTTP_201_CREATED, tags=["Items"])
async def create_item(item: ItemCreate):
    """Create a new item (will be replicated to Azure/GCP)."""
    conn = get_db_connection()
    if not conn:
        raise HTTPException(status_code=503, detail="Database unavailable")

    try:
        with conn.cursor() as cur:
            cur.execute(
                """INSERT INTO items (name, description, value)
                   VALUES (%s, %s, %s)
                   RETURNING id, created_at, updated_at""",
                (item.name, item.description, item.value)
            )
            item_id, created_at, updated_at = cur.fetchone()

            # Log to audit table
            cur.execute(
                "INSERT INTO audit_log (action, entity_type, entity_id, cloud_source) "
                "VALUES (%s, %s, %s, %s)",
                ("CREATE", "item", item_id, CONFIG["cloud_provider"])
            )

        logger.info(f"Created item {item_id} on {CONFIG['cloud_provider']}")
        return {
            "id": str(item_id),
            "name": item.name,
            "description": item.description,
            "value": item.value,
            "created_at": str(created_at),
            "updated_at": str(updated_at),
            "cloud": CONFIG["cloud_provider"]
        }

    except Exception as e:
        logger.error(f"Error creating item: {e}")
        raise HTTPException(status_code=500, detail="Internal server error")


@app.get("/api/v1/items/{item_id}", tags=["Items"])
async def get_item(item_id: str):
    """Get a single item by ID."""
    # Try cache first
    client = get_redis_client()
    if client:
        cached = client.get(f"item:{item_id}")
        if cached:
            return {"item": eval(cached), "source": "cache", "cloud": CONFIG["cloud_provider"]}

    conn = get_db_connection()
    if not conn:
        raise HTTPException(status_code=503, detail="Database unavailable")

    try:
        with conn.cursor() as cur:
            cur.execute(
                "SELECT id, name, description, value, created_at, updated_at "
                "FROM items WHERE id = %s",
                (item_id,)
            )
            row = cur.fetchone()

        if not row:
            raise HTTPException(status_code=404, detail=f"Item {item_id} not found")

        item = {
            "id": str(row[0]), "name": row[1], "description": row[2],
            "value": float(row[3]) if row[3] else None,
            "created_at": str(row[4]), "updated_at": str(row[5])
        }

        if client:
            client.setex(f"item:{item_id}", 300, str(item))

        return {"item": item, "source": "database", "cloud": CONFIG["cloud_provider"]}

    except HTTPException:
        raise
    except Exception as e:
        logger.error(f"Error fetching item {item_id}: {e}")
        raise HTTPException(status_code=500, detail="Internal server error")


@app.delete("/api/v1/items/{item_id}", tags=["Items"])
async def delete_item(item_id: str):
    """Delete an item."""
    conn = get_db_connection()
    if not conn:
        raise HTTPException(status_code=503, detail="Database unavailable")

    try:
        with conn.cursor() as cur:
            cur.execute("DELETE FROM items WHERE id = %s RETURNING id", (item_id,))
            deleted = cur.fetchone()

        if not deleted:
            raise HTTPException(status_code=404, detail=f"Item {item_id} not found")

        client = get_redis_client()
        if client:
            client.delete(f"item:{item_id}")

        return {"message": f"Item {item_id} deleted", "cloud": CONFIG["cloud_provider"]}

    except HTTPException:
        raise
    except Exception as e:
        logger.error(f"Error deleting item {item_id}: {e}")
        raise HTTPException(status_code=500, detail="Internal server error")


@app.get("/api/v1/metrics", tags=["Monitoring"])
async def get_metrics():
    """Basic application metrics for monitoring dashboards."""
    conn = get_db_connection()
    item_count = 0
    if conn:
        try:
            with conn.cursor() as cur:
                cur.execute("SELECT COUNT(*) FROM items")
                item_count = cur.fetchone()[0]
        except Exception:
            pass

    return {
        "cloud_provider": CONFIG["cloud_provider"],
        "environment": CONFIG["app_env"],
        "uptime_seconds": round(time.time() - _start_time, 2),
        "database_items": item_count,
        "timestamp": datetime.now(timezone.utc).isoformat(),
    }


# ─────────────────────────────────────────────
# ENTRY POINT
# ─────────────────────────────────────────────
if __name__ == "__main__":
    uvicorn.run(
        "app:app",
        host="0.0.0.0",
        port=8000,
        reload=CONFIG["app_env"] == "development",
        log_level=CONFIG["app_env"] == "production" and "warning" or "info",
        workers=1 if CONFIG["app_env"] == "development" else 4,
    )
