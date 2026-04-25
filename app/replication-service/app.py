"""
Multi-Cloud DR System — Replication Service
Performs continuous, transactional data synchronization from
AWS RDS (PostgreSQL) → Azure SQL Database.

Strategy: Change-data-capture via audit timestamp columns.
All writes insert a record; replication polls for new records
and applies them to the target in batches.
"""

import os
import time
import asyncio
import logging
from datetime import datetime, timezone, timedelta
from typing import List, Dict, Optional, Tuple

import psycopg2
import psycopg2.extras
from fastapi import FastAPI
from fastapi.responses import JSONResponse
import uvicorn

# ─────────────────────────────────────────────
# CONFIGURATION
# ─────────────────────────────────────────────
logging.basicConfig(
    level=getattr(logging, os.getenv("LOG_LEVEL", "INFO")),
    format="%(asctime)s | %(levelname)s | %(name)s | %(message)s",
)
logger = logging.getLogger("replication-service")

CONFIG = {
    # Source (AWS RDS / Primary)
    "source_db_host":     os.getenv("SOURCE_DB_HOST", "localhost"),
    "source_db_port":     int(os.getenv("SOURCE_DB_PORT", "5432")),
    "source_db_name":     os.getenv("SOURCE_DB_NAME", "mcdr_db"),
    "source_db_user":     os.getenv("SOURCE_DB_USER", "mcdr_admin"),
    "source_db_password": os.getenv("SOURCE_DB_PASSWORD", ""),
    # Target (Azure SQL / Secondary)
    "target_db_host":     os.getenv("TARGET_DB_HOST", "localhost"),
    "target_db_port":     int(os.getenv("TARGET_DB_PORT", "5433")),
    "target_db_name":     os.getenv("TARGET_DB_NAME", "mcdr_db"),
    "target_db_user":     os.getenv("TARGET_DB_USER", "mcdr_admin"),
    "target_db_password": os.getenv("TARGET_DB_PASSWORD", ""),
    # Replication settings
    "replication_interval": int(os.getenv("REPLICATION_INTERVAL", "60")),   # seconds
    "batch_size":            int(os.getenv("BATCH_SIZE", "1000")),
    "max_lag_seconds":       int(os.getenv("MAX_LAG_SECONDS", "300")),       # alert threshold
}

# Tables to replicate (name → primary key)
REPLICATED_TABLES = {
    "items":          "id",
    "audit_log":      "id",
    "failover_events": "id",
}

# ─────────────────────────────────────────────
# REPLICATION STATE
# ─────────────────────────────────────────────
_stats = {
    "start_time":         time.time(),
    "total_synced":       0,
    "total_errors":       0,
    "last_sync_time":     None,
    "last_sync_duration": None,
    "last_watermarks":    {},   # table → last replicated timestamp
    "is_running":         False,
    "sync_count":         0,
    "lag_seconds":        0,
}


# ─────────────────────────────────────────────
# DATABASE HELPERS
# ─────────────────────────────────────────────
def get_connection(host: str, port: int, dbname: str,
                   user: str, password: str, label: str) -> Optional[psycopg2.extensions.connection]:
    """Create a new database connection."""
    try:
        conn = psycopg2.connect(
            host=host, port=port, dbname=dbname,
            user=user, password=password,
            connect_timeout=10,
            application_name=f"mcdr-replication-{label}",
            cursor_factory=psycopg2.extras.RealDictCursor
        )
        conn.autocommit = False
        logger.info(f"Connected to {label} DB at {host}:{port}")
        return conn
    except Exception as e:
        logger.error(f"Failed to connect to {label} DB: {e}")
        return None


def get_source_conn():
    return get_connection(
        CONFIG["source_db_host"], CONFIG["source_db_port"],
        CONFIG["source_db_name"], CONFIG["source_db_user"],
        CONFIG["source_db_password"], "source(AWS)"
    )


def get_target_conn():
    return get_connection(
        CONFIG["target_db_host"], CONFIG["target_db_port"],
        CONFIG["target_db_name"], CONFIG["target_db_user"],
        CONFIG["target_db_password"], "target(Azure)"
    )


# ─────────────────────────────────────────────
# SCHEMA SYNC
# ─────────────────────────────────────────────
def ensure_target_schema(target_conn: psycopg2.extensions.connection):
    """Create tables on target if they don't exist (schema-only replication)."""
    ddl_statements = [
        """
        CREATE TABLE IF NOT EXISTS items (
            id UUID PRIMARY KEY,
            name VARCHAR(255) NOT NULL,
            description TEXT,
            value DECIMAL(15,2),
            created_at TIMESTAMPTZ DEFAULT NOW(),
            updated_at TIMESTAMPTZ DEFAULT NOW(),
            _replicated_at TIMESTAMPTZ DEFAULT NOW()
        )
        """,
        """
        CREATE TABLE IF NOT EXISTS audit_log (
            id SERIAL PRIMARY KEY,
            action VARCHAR(50),
            entity_type VARCHAR(50),
            entity_id UUID,
            cloud_source VARCHAR(10),
            timestamp TIMESTAMPTZ DEFAULT NOW(),
            _replicated_at TIMESTAMPTZ DEFAULT NOW()
        )
        """,
        """
        CREATE TABLE IF NOT EXISTS failover_events (
            id SERIAL PRIMARY KEY,
            direction VARCHAR(20),
            reason TEXT,
            triggered_at TIMESTAMPTZ DEFAULT NOW(),
            _replicated_at TIMESTAMPTZ DEFAULT NOW()
        )
        """,
        """
        CREATE TABLE IF NOT EXISTS replication_watermarks (
            table_name VARCHAR(100) PRIMARY KEY,
            last_replicated_at TIMESTAMPTZ,
            last_replicated_id BIGINT,
            updated_at TIMESTAMPTZ DEFAULT NOW()
        )
        """,
    ]

    try:
        with target_conn.cursor() as cur:
            for ddl in ddl_statements:
                cur.execute(ddl)
        target_conn.commit()
        logger.info("✅ Target schema verified / created")
    except Exception as e:
        target_conn.rollback()
        logger.error(f"Schema sync failed: {e}")
        raise


# ─────────────────────────────────────────────
# WATERMARK MANAGEMENT
# ─────────────────────────────────────────────
def get_watermark(target_conn: psycopg2.extensions.connection,
                  table_name: str) -> Optional[datetime]:
    """Get the last successfully replicated timestamp for a table."""
    try:
        with target_conn.cursor() as cur:
            cur.execute(
                "SELECT last_replicated_at FROM replication_watermarks WHERE table_name = %s",
                (table_name,)
            )
            row = cur.fetchone()
            if row:
                return row["last_replicated_at"]
    except Exception:
        pass
    # Default: replicate last 24 hours if no watermark
    return datetime.now(timezone.utc) - timedelta(hours=24)


def update_watermark(target_conn: psycopg2.extensions.connection,
                     table_name: str, last_ts: datetime):
    """Update the replication watermark after successful sync."""
    try:
        with target_conn.cursor() as cur:
            cur.execute("""
                INSERT INTO replication_watermarks (table_name, last_replicated_at, updated_at)
                VALUES (%s, %s, NOW())
                ON CONFLICT (table_name) DO UPDATE
                SET last_replicated_at = EXCLUDED.last_replicated_at,
                    updated_at = NOW()
            """, (table_name, last_ts))
    except Exception as e:
        logger.error(f"Watermark update failed for {table_name}: {e}")


# ─────────────────────────────────────────────
# TABLE REPLICATION
# ─────────────────────────────────────────────
def replicate_items(source_conn, target_conn, since: datetime) -> Tuple[int, Optional[datetime]]:
    """Replicate 'items' table changes since the given watermark."""
    synced = 0
    latest_ts = since

    try:
        with source_conn.cursor() as src_cur:
            # Fetch new/updated rows since watermark
            src_cur.execute("""
                SELECT id, name, description, value, created_at, updated_at
                FROM items
                WHERE updated_at > %s
                ORDER BY updated_at ASC
                LIMIT %s
            """, (since, CONFIG["batch_size"]))
            rows = src_cur.fetchall()

        if not rows:
            return 0, since

        with target_conn.cursor() as tgt_cur:
            for row in rows:
                tgt_cur.execute("""
                    INSERT INTO items (id, name, description, value, created_at, updated_at, _replicated_at)
                    VALUES (%(id)s, %(name)s, %(description)s, %(value)s,
                            %(created_at)s, %(updated_at)s, NOW())
                    ON CONFLICT (id) DO UPDATE SET
                        name         = EXCLUDED.name,
                        description  = EXCLUDED.description,
                        value        = EXCLUDED.value,
                        updated_at   = EXCLUDED.updated_at,
                        _replicated_at = NOW()
                    WHERE items.updated_at < EXCLUDED.updated_at
                """, dict(row))
                synced += 1
                if row["updated_at"] > latest_ts:
                    latest_ts = row["updated_at"]

        target_conn.commit()
        return synced, latest_ts

    except Exception as e:
        target_conn.rollback()
        logger.error(f"Error replicating items: {e}")
        return 0, since


def replicate_audit_log(source_conn, target_conn, since: datetime) -> Tuple[int, Optional[datetime]]:
    """Replicate audit_log table — append only, no updates."""
    synced = 0
    latest_ts = since

    try:
        with source_conn.cursor() as src_cur:
            src_cur.execute("""
                SELECT id, action, entity_type, entity_id, cloud_source, timestamp
                FROM audit_log
                WHERE timestamp > %s
                ORDER BY timestamp ASC
                LIMIT %s
            """, (since, CONFIG["batch_size"]))
            rows = src_cur.fetchall()

        if not rows:
            return 0, since

        with target_conn.cursor() as tgt_cur:
            for row in rows:
                tgt_cur.execute("""
                    INSERT INTO audit_log (action, entity_type, entity_id, cloud_source, timestamp, _replicated_at)
                    VALUES (%(action)s, %(entity_type)s, %(entity_id)s, %(cloud_source)s, %(timestamp)s, NOW())
                    ON CONFLICT DO NOTHING
                """, dict(row))
                synced += 1
                if row["timestamp"] > latest_ts:
                    latest_ts = row["timestamp"]

        target_conn.commit()
        return synced, latest_ts

    except Exception as e:
        target_conn.rollback()
        logger.error(f"Error replicating audit_log: {e}")
        return 0, since


def run_full_sync_cycle() -> Dict:
    """Execute one complete replication cycle across all tables."""
    cycle_start = time.time()
    results = {}
    total_synced = 0

    source_conn = get_source_conn()
    target_conn = get_target_conn()

    if not source_conn or not target_conn:
        logger.error("Cannot run sync — connection failure")
        return {"error": "connection_failure", "synced": 0}

    try:
        # Ensure schema exists on target
        ensure_target_schema(target_conn)

        # Replicate each table
        for table, pk in REPLICATED_TABLES.items():
            watermark = get_watermark(target_conn, table)

            if table == "items":
                synced, new_watermark = replicate_items(source_conn, target_conn, watermark)
            elif table == "audit_log":
                synced, new_watermark = replicate_audit_log(source_conn, target_conn, watermark)
            else:
                synced, new_watermark = 0, watermark   # Skip unsupported tables

            if synced > 0:
                update_watermark(target_conn, table, new_watermark)
                target_conn.commit()
                logger.info(f"  ✅ {table}: {synced} rows replicated (watermark → {new_watermark})")

            results[table] = {"synced": synced, "watermark": str(new_watermark)}
            total_synced += synced
            _stats["last_watermarks"][table] = str(new_watermark)

    except Exception as e:
        logger.error(f"Sync cycle error: {e}")
        results["error"] = str(e)
    finally:
        source_conn.close()
        target_conn.close()

    duration = round(time.time() - cycle_start, 2)
    _stats["total_synced"]       += total_synced
    _stats["last_sync_time"]      = datetime.now(timezone.utc).isoformat()
    _stats["last_sync_duration"]  = duration
    _stats["sync_count"]         += 1

    if total_synced > 0:
        logger.info(f"🔄 Sync #{_stats['sync_count']} complete: {total_synced} rows in {duration}s")

    return {
        "synced": total_synced,
        "duration_seconds": duration,
        "tables": results,
    }


# ─────────────────────────────────────────────
# BACKGROUND REPLICATION LOOP
# ─────────────────────────────────────────────
async def replication_loop():
    """Background async task that runs replication on a schedule."""
    logger.info(
        f"🔄 Replication service started | interval={CONFIG['replication_interval']}s | "
        f"batch={CONFIG['batch_size']}"
    )
    _stats["is_running"] = True

    while True:
        try:
            loop = asyncio.get_event_loop()
            # Run sync in thread pool (psycopg2 is blocking)
            await loop.run_in_executor(None, run_full_sync_cycle)

            # Calculate replication lag
            if _stats["last_sync_time"]:
                last_sync = datetime.fromisoformat(_stats["last_sync_time"])
                _stats["lag_seconds"] = round(
                    (datetime.now(timezone.utc) - last_sync).total_seconds(), 1
                )

            # Alert if lag exceeds threshold
            if _stats["lag_seconds"] > CONFIG["max_lag_seconds"]:
                logger.warning(
                    f"🔴 REPLICATION LAG: {_stats['lag_seconds']}s "
                    f"exceeds threshold of {CONFIG['max_lag_seconds']}s!"
                )

        except Exception as e:
            _stats["total_errors"] += 1
            logger.error(f"Replication loop error: {e}")

        await asyncio.sleep(CONFIG["replication_interval"])


# ─────────────────────────────────────────────
# FASTAPI APP
# ─────────────────────────────────────────────
from contextlib import asynccontextmanager

@asynccontextmanager
async def lifespan(app: FastAPI):
    task = asyncio.create_task(replication_loop())
    yield
    task.cancel()
    _stats["is_running"] = False


app = FastAPI(
    title="Multi-Cloud DR — Replication Service",
    description="Real-time data replication from AWS RDS to Azure SQL",
    version="1.0.0",
    lifespan=lifespan,
)


@app.get("/health", tags=["Health"])
async def health():
    return {
        "status": "healthy",
        "service": "replication-service",
        "is_running": _stats["is_running"],
    }


@app.get("/status", tags=["Replication"])
async def replication_status():
    """Current replication status and statistics."""
    return {
        "service":             "replication-service",
        "is_running":          _stats["is_running"],
        "uptime_seconds":      round(time.time() - _stats["start_time"], 2),
        "sync_count":          _stats["sync_count"],
        "total_rows_synced":   _stats["total_synced"],
        "total_errors":        _stats["total_errors"],
        "last_sync_time":      _stats["last_sync_time"],
        "last_sync_duration":  _stats["last_sync_duration"],
        "replication_lag_sec": _stats["lag_seconds"],
        "lag_status":          "ok" if _stats["lag_seconds"] < CONFIG["max_lag_seconds"] else "high",
        "watermarks":          _stats["last_watermarks"],
        "config": {
            "interval_seconds": CONFIG["replication_interval"],
            "batch_size":       CONFIG["batch_size"],
            "source":           f"{CONFIG['source_db_host']}:{CONFIG['source_db_port']}",
            "target":           f"{CONFIG['target_db_host']}:{CONFIG['target_db_port']}",
        },
        "timestamp": datetime.now(timezone.utc).isoformat(),
    }


@app.post("/sync/trigger", tags=["Replication"])
async def trigger_manual_sync():
    """Manually trigger an immediate replication cycle."""
    logger.info("Manual sync triggered via API")
    loop = asyncio.get_event_loop()
    result = await loop.run_in_executor(None, run_full_sync_cycle)
    return {"message": "Manual sync complete", "result": result}


@app.post("/sync/verify", tags=["Replication"])
async def verify_data_integrity():
    """Compare row counts between source and target for integrity check."""
    source_conn = get_source_conn()
    target_conn = get_target_conn()

    if not source_conn or not target_conn:
        return {"status": "error", "message": "Cannot connect to databases"}

    verification = {}
    try:
        for table in REPLICATED_TABLES.keys():
            with source_conn.cursor() as src_cur:
                src_cur.execute(f"SELECT COUNT(*) as cnt FROM {table}")
                src_count = src_cur.fetchone()["cnt"]

            with target_conn.cursor() as tgt_cur:
                try:
                    tgt_cur.execute(f"SELECT COUNT(*) as cnt FROM {table}")
                    tgt_count = tgt_cur.fetchone()["cnt"]
                except Exception:
                    tgt_count = 0

            diff = src_count - tgt_count
            verification[table] = {
                "source_rows": src_count,
                "target_rows": tgt_count,
                "difference":  diff,
                "in_sync":     diff == 0,
            }
    finally:
        source_conn.close()
        target_conn.close()

    all_in_sync = all(v["in_sync"] for v in verification.values())
    return {
        "status":      "in_sync" if all_in_sync else "out_of_sync",
        "all_in_sync": all_in_sync,
        "tables":      verification,
        "timestamp":   datetime.now(timezone.utc).isoformat(),
    }


if __name__ == "__main__":
    uvicorn.run("app:app", host="0.0.0.0", port=8002, reload=False)
