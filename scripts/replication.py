#!/usr/bin/env python3
"""
Multi-Cloud DR System — Replication Utility Script
Standalone CLI tool for managing, monitoring, and verifying
data replication between AWS RDS and Azure SQL.

Usage:
    python3 replication.py --status          # Show replication status
    python3 replication.py --sync            # Run immediate sync
    python3 replication.py --verify          # Verify data integrity
    python3 replication.py --full-sync       # Full resync from scratch
    python3 replication.py --lag             # Show replication lag
"""

import os
import sys
import time
import argparse
import logging
from datetime import datetime, timezone, timedelta
from typing import Dict, Tuple, Optional

import psycopg2
import psycopg2.extras

# ─────────────────────────────────────────────
# CONFIGURATION
# ─────────────────────────────────────────────
logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s | %(levelname)s | %(message)s"
)
logger = logging.getLogger("replication-cli")

SOURCE_CONFIG = {
    "host":     os.getenv("SOURCE_DB_HOST", "localhost"),
    "port":     int(os.getenv("SOURCE_DB_PORT", "5432")),
    "dbname":   os.getenv("SOURCE_DB_NAME", "mcdr_db"),
    "user":     os.getenv("SOURCE_DB_USER", "mcdr_admin"),
    "password": os.getenv("SOURCE_DB_PASSWORD", ""),
}

TARGET_CONFIG = {
    "host":     os.getenv("TARGET_DB_HOST", "localhost"),
    "port":     int(os.getenv("TARGET_DB_PORT", "5433")),
    "dbname":   os.getenv("TARGET_DB_NAME", "mcdr_db"),
    "user":     os.getenv("TARGET_DB_USER", "mcdr_admin"),
    "password": os.getenv("TARGET_DB_PASSWORD", ""),
}

TABLES = ["items", "audit_log", "failover_events"]
BATCH_SIZE = int(os.getenv("BATCH_SIZE", "1000"))

# ANSI colors
GREEN  = "\033[92m"
RED    = "\033[91m"
YELLOW = "\033[93m"
BLUE   = "\033[94m"
BOLD   = "\033[1m"
RESET  = "\033[0m"


# ─────────────────────────────────────────────
# CONNECTION HELPERS
# ─────────────────────────────────────────────
def connect(config: Dict, label: str) -> psycopg2.extensions.connection:
    """Connect to a database, exit on failure."""
    try:
        conn = psycopg2.connect(
            **config,
            connect_timeout=10,
            application_name=f"mcdr-replication-cli-{label}",
            cursor_factory=psycopg2.extras.RealDictCursor
        )
        conn.autocommit = False
        logger.info(f"Connected to {label}: {config['host']}:{config['port']}/{config['dbname']}")
        return conn
    except Exception as e:
        logger.error(f"❌ Cannot connect to {label}: {e}")
        sys.exit(1)


# ─────────────────────────────────────────────
# TABLE ROW COUNTS
# ─────────────────────────────────────────────
def get_row_count(conn, table: str) -> int:
    """Get approximate row count for a table."""
    try:
        with conn.cursor() as cur:
            # Use pg_class for fast approximate count on large tables
            cur.execute("""
                SELECT reltuples::BIGINT AS estimate
                FROM pg_class
                WHERE relname = %s
            """, (table,))
            row = cur.fetchone()
            if row and row["estimate"] > 0:
                return int(row["estimate"])
            # Fall back to exact count for small tables
            cur.execute(f"SELECT COUNT(*) as cnt FROM {table}")  # nosec
            return cur.fetchone()["cnt"]
    except Exception:
        return -1


def get_exact_count(conn, table: str) -> int:
    """Get exact row count (slower but accurate)."""
    try:
        with conn.cursor() as cur:
            cur.execute(f"SELECT COUNT(*) as cnt FROM {table}")  # nosec
            return cur.fetchone()["cnt"]
    except Exception:
        return -1


# ─────────────────────────────────────────────
# WATERMARK HELPERS
# ─────────────────────────────────────────────
def get_watermark(conn, table: str) -> Optional[datetime]:
    """Read last replication timestamp for a table from target DB."""
    try:
        with conn.cursor() as cur:
            cur.execute("""
                SELECT last_replicated_at
                FROM replication_watermarks
                WHERE table_name = %s
            """, (table,))
            row = cur.fetchone()
            return row["last_replicated_at"] if row else None
    except Exception:
        return None


def set_watermark(conn, table: str, ts: datetime):
    """Update replication watermark after successful sync."""
    try:
        with conn.cursor() as cur:
            cur.execute("""
                INSERT INTO replication_watermarks (table_name, last_replicated_at, updated_at)
                VALUES (%s, %s, NOW())
                ON CONFLICT (table_name) DO UPDATE
                SET last_replicated_at = EXCLUDED.last_replicated_at,
                    updated_at = NOW()
            """, (table, ts))
        conn.commit()
    except Exception as e:
        conn.rollback()
        logger.warning(f"Watermark update failed for {table}: {e}")


# ─────────────────────────────────────────────
# SYNC OPERATIONS
# ─────────────────────────────────────────────
def sync_items(src_conn, tgt_conn, since: datetime) -> Tuple[int, Optional[datetime]]:
    """Sync the items table using upsert logic."""
    synced = 0
    latest_ts = since

    with src_conn.cursor() as cur:
        cur.execute("""
            SELECT id, name, description, value, created_at, updated_at
            FROM items
            WHERE updated_at > %s
            ORDER BY updated_at ASC
            LIMIT %s
        """, (since, BATCH_SIZE))
        rows = cur.fetchall()

    if not rows:
        return 0, since

    with tgt_conn.cursor() as cur:
        for row in rows:
            cur.execute("""
                INSERT INTO items (id, name, description, value, created_at, updated_at, _replicated_at)
                VALUES (%(id)s, %(name)s, %(description)s, %(value)s,
                        %(created_at)s, %(updated_at)s, NOW())
                ON CONFLICT (id) DO UPDATE SET
                    name           = EXCLUDED.name,
                    description    = EXCLUDED.description,
                    value          = EXCLUDED.value,
                    updated_at     = EXCLUDED.updated_at,
                    _replicated_at = NOW()
                WHERE items.updated_at < EXCLUDED.updated_at
            """, dict(row))
            synced += 1
            if row["updated_at"] > latest_ts:
                latest_ts = row["updated_at"]

    tgt_conn.commit()
    return synced, latest_ts


def sync_append_only(src_conn, tgt_conn, table: str,
                     ts_col: str, since: datetime) -> Tuple[int, Optional[datetime]]:
    """Sync append-only tables (audit_log, failover_events)."""
    synced = 0
    latest_ts = since

    with src_conn.cursor() as cur:
        cur.execute(f"""
            SELECT * FROM {table}
            WHERE {ts_col} > %s
            ORDER BY {ts_col} ASC
            LIMIT %s
        """, (since, BATCH_SIZE))  # nosec (table names are hardcoded constants)
        rows = cur.fetchall()

    if not rows:
        return 0, since

    with tgt_conn.cursor() as cur:
        for row in rows:
            row_dict = dict(row)
            row_dict.pop("_replicated_at", None)
            cols = ", ".join(row_dict.keys())
            placeholders = ", ".join([f"%({k})s" for k in row_dict])
            cur.execute(f"""
                INSERT INTO {table} ({cols}, _replicated_at)
                VALUES ({placeholders}, NOW())
                ON CONFLICT DO NOTHING
            """, row_dict)  # nosec
            synced += 1
            if row[ts_col] > latest_ts:
                latest_ts = row[ts_col]

    tgt_conn.commit()
    return synced, latest_ts


def run_sync_cycle(src_conn, tgt_conn, full: bool = False) -> Dict:
    """Execute one complete sync cycle across all tables."""
    results = {}
    total = 0
    start = time.time()

    table_config = {
        "items":           ("updated_at", sync_items, None),
        "audit_log":       ("timestamp",  None, "timestamp"),
        "failover_events": ("triggered_at", None, "triggered_at"),
    }

    default_since = datetime.now(timezone.utc) - (
        timedelta(days=365 * 5) if full
        else timedelta(hours=24)
    )

    for table, (ts_col, special_fn, append_ts_col) in table_config.items():
        since = default_since if full else (get_watermark(tgt_conn, table) or default_since)

        try:
            if special_fn:
                synced, new_wm = special_fn(src_conn, tgt_conn, since)
            else:
                synced, new_wm = sync_append_only(src_conn, tgt_conn, table, append_ts_col, since)

            if synced > 0:
                set_watermark(tgt_conn, table, new_wm)

            results[table] = {"synced": synced, "watermark": str(new_wm), "status": "ok"}
            total += synced

        except Exception as e:
            results[table] = {"synced": 0, "status": "error", "error": str(e)}
            logger.error(f"  ❌ {table}: {e}")

    duration = round(time.time() - start, 3)
    return {"total": total, "duration_s": duration, "tables": results}


# ─────────────────────────────────────────────
# INTEGRITY VERIFICATION
# ─────────────────────────────────────────────
def verify_integrity(src_conn, tgt_conn) -> Dict:
    """Compare source vs target row counts and identify drift."""
    print(f"\n{BOLD}{'─'*60}{RESET}")
    print(f"{BOLD}  DATA INTEGRITY VERIFICATION{RESET}")
    print(f"{'─'*60}")
    print(f"  {'TABLE':<25} {'SOURCE':>10} {'TARGET':>10} {'DIFF':>8} {'STATUS':>10}")
    print(f"{'─'*60}")

    results = {}
    all_ok = True

    for table in TABLES:
        src_count = get_exact_count(src_conn, table)
        tgt_count = get_exact_count(tgt_conn, table)

        if src_count == -1 or tgt_count == -1:
            status = "ERROR"
            diff = "N/A"
            color = RED
        else:
            diff_num = src_count - tgt_count
            diff = str(diff_num)
            if diff_num == 0:
                status = "IN SYNC"
                color = GREEN
            elif diff_num <= 10:
                status = "MINOR LAG"
                color = YELLOW
                all_ok = False
            else:
                status = "OUT OF SYNC"
                color = RED
                all_ok = False

        src_str = f"{src_count:,}" if src_count >= 0 else "N/A"
        tgt_str = f"{tgt_count:,}" if tgt_count >= 0 else "N/A"
        print(f"  {table:<25} {src_str:>10} {tgt_str:>10} {diff:>8} {color}{status:>10}{RESET}")

        results[table] = {
            "source_rows": src_count,
            "target_rows": tgt_count,
            "in_sync": diff_num == 0 if isinstance(diff_num, int) else False,
        }

    print(f"{'─'*60}")
    overall = f"{GREEN}✅ ALL TABLES IN SYNC{RESET}" if all_ok else f"{RED}❌ REPLICATION DRIFT DETECTED{RESET}"
    print(f"  Overall: {overall}")
    print(f"{'─'*60}\n")

    return {"all_in_sync": all_ok, "tables": results}


# ─────────────────────────────────────────────
# STATUS DISPLAY
# ─────────────────────────────────────────────
def show_status(src_conn, tgt_conn):
    """Display current replication status and watermarks."""
    print(f"\n{BOLD}{'═'*60}{RESET}")
    print(f"{BOLD}  MULTI-CLOUD DR — REPLICATION STATUS{RESET}")
    print(f"{'═'*60}")
    print(f"  Source : {SOURCE_CONFIG['host']}:{SOURCE_CONFIG['port']} (AWS RDS)")
    print(f"  Target : {TARGET_CONFIG['host']}:{TARGET_CONFIG['port']} (Azure SQL)")
    print(f"  Time   : {datetime.now(timezone.utc).isoformat()}")
    print(f"{'─'*60}")
    print(f"  {'TABLE':<25} {'SOURCE ROWS':>12} {'TARGET ROWS':>12} {'LAST SYNC':>20}")
    print(f"{'─'*60}")

    for table in TABLES:
        src_count = get_row_count(src_conn, table)
        tgt_count = get_row_count(tgt_conn, table)
        watermark = get_watermark(tgt_conn, table)
        wm_str = watermark.strftime("%Y-%m-%d %H:%M") if watermark else "never"
        src_str = f"{src_count:,}" if src_count >= 0 else "N/A"
        tgt_str = f"{tgt_count:,}" if tgt_count >= 0 else "N/A"
        print(f"  {table:<25} {src_str:>12} {tgt_str:>12} {wm_str:>20}")

    print(f"{'═'*60}\n")


# ─────────────────────────────────────────────
# REPLICATION LAG
# ─────────────────────────────────────────────
def show_lag(src_conn, tgt_conn):
    """Show estimated replication lag per table."""
    print(f"\n{BOLD}REPLICATION LAG{RESET}")
    print(f"{'─'*50}")

    for table in TABLES:
        watermark = get_watermark(tgt_conn, table)
        if watermark:
            lag = datetime.now(timezone.utc) - watermark
            lag_seconds = lag.total_seconds()
            if lag_seconds < 60:
                color = GREEN
                label = f"{lag_seconds:.0f}s"
            elif lag_seconds < 300:
                color = YELLOW
                label = f"{lag_seconds/60:.1f}m"
            else:
                color = RED
                label = f"{lag_seconds/60:.1f}m ⚠️"
            print(f"  {table:<25} {color}{label}{RESET}")
        else:
            print(f"  {table:<25} {YELLOW}never synced{RESET}")

    print(f"{'─'*50}\n")


# ─────────────────────────────────────────────
# CLI ENTRY POINT
# ─────────────────────────────────────────────
def main():
    parser = argparse.ArgumentParser(
        description="Multi-Cloud DR — Replication Utility",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="""
Examples:
  python3 replication.py --status          Show replication status
  python3 replication.py --sync            Run one sync cycle
  python3 replication.py --verify          Verify data integrity
  python3 replication.py --full-sync       Full resync (slow!)
  python3 replication.py --lag             Show replication lag
        """
    )
    parser.add_argument("--status",    action="store_true", help="Show current replication status")
    parser.add_argument("--sync",      action="store_true", help="Run one sync cycle")
    parser.add_argument("--verify",    action="store_true", help="Verify data integrity")
    parser.add_argument("--full-sync", action="store_true", help="Full re-sync from scratch")
    parser.add_argument("--lag",       action="store_true", help="Show replication lag per table")
    parser.add_argument("--verbose",   action="store_true", help="Enable debug logging")

    args = parser.parse_args()

    if args.verbose:
        logging.getLogger().setLevel(logging.DEBUG)

    if not any(vars(args).values()):
        parser.print_help()
        sys.exit(0)

    print(f"\n{BOLD}Multi-Cloud DR — Replication CLI{RESET}")
    print(f"Connecting to databases...\n")

    src = connect(SOURCE_CONFIG, "source(AWS)")
    tgt = connect(TARGET_CONFIG, "target(Azure)")

    try:
        if args.status:
            show_status(src, tgt)

        if args.lag:
            show_lag(src, tgt)

        if args.sync or args.full_sync:
            is_full = args.full_sync
            label = "FULL SYNC" if is_full else "INCREMENTAL SYNC"
            print(f"\n{BOLD}Running {label}...{RESET}")
            result = run_sync_cycle(src, tgt, full=is_full)
            print(f"  ✅ {label} complete: {result['total']} rows in {result['duration_s']}s")
            for table, info in result["tables"].items():
                status_icon = "✅" if info["status"] == "ok" else "❌"
                print(f"     {status_icon} {table}: {info.get('synced', 0)} rows synced")

        if args.verify:
            verify_integrity(src, tgt)

    finally:
        src.close()
        tgt.close()


if __name__ == "__main__":
    main()
