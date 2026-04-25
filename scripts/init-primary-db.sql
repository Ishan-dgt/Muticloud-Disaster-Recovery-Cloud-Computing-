-- ============================================================
-- Multi-Cloud DR — PostgreSQL Initialization Script
-- Runs on first container start via docker-entrypoint-initdb.d
-- ============================================================

-- Enable useful extensions
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";
CREATE EXTENSION IF NOT EXISTS "pg_stat_statements";

-- ─────────────────────────────────────────────
-- CORE TABLES
-- ─────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS items (
    id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    name        VARCHAR(255) NOT NULL,
    description TEXT,
    value       DECIMAL(15,2),
    created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS audit_log (
    id           SERIAL PRIMARY KEY,
    action       VARCHAR(50)  NOT NULL,
    entity_type  VARCHAR(50),
    entity_id    UUID,
    cloud_source VARCHAR(10)  DEFAULT 'aws',
    timestamp    TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS failover_events (
    id           SERIAL PRIMARY KEY,
    direction    VARCHAR(20) NOT NULL,
    reason       TEXT,
    triggered_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS replication_watermarks (
    table_name          VARCHAR(100) PRIMARY KEY,
    last_replicated_at  TIMESTAMPTZ,
    last_replicated_id  BIGINT,
    updated_at          TIMESTAMPTZ DEFAULT NOW()
);

-- ─────────────────────────────────────────────
-- INDEXES
-- ─────────────────────────────────────────────
CREATE INDEX IF NOT EXISTS idx_items_updated_at   ON items (updated_at DESC);
CREATE INDEX IF NOT EXISTS idx_items_created_at   ON items (created_at DESC);
CREATE INDEX IF NOT EXISTS idx_audit_log_timestamp ON audit_log (timestamp DESC);
CREATE INDEX IF NOT EXISTS idx_audit_log_entity   ON audit_log (entity_type, entity_id);
CREATE INDEX IF NOT EXISTS idx_failover_triggered  ON failover_events (triggered_at DESC);

-- ─────────────────────────────────────────────
-- AUTO-UPDATE updated_at TRIGGER
-- ─────────────────────────────────────────────
CREATE OR REPLACE FUNCTION update_updated_at_column()
RETURNS TRIGGER AS $$
BEGIN
    NEW.updated_at = NOW();
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER items_updated_at
    BEFORE UPDATE ON items
    FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();

-- ─────────────────────────────────────────────
-- SEED DATA (development only)
-- ─────────────────────────────────────────────
INSERT INTO items (name, description, value) VALUES
    ('Sample Product A', 'First seed product for development testing', 99.99),
    ('Sample Product B', 'Second seed product to test replication', 149.50),
    ('Sample Product C', 'Third seed product with null value', NULL)
ON CONFLICT DO NOTHING;

INSERT INTO audit_log (action, entity_type, cloud_source) VALUES
    ('INIT', 'system', 'aws')
ON CONFLICT DO NOTHING;

INSERT INTO replication_watermarks (table_name, last_replicated_at) VALUES
    ('items',           NOW() - INTERVAL '1 hour'),
    ('audit_log',       NOW() - INTERVAL '1 hour'),
    ('failover_events', NOW() - INTERVAL '1 hour')
ON CONFLICT DO NOTHING;

-- Confirm init complete
DO $$ BEGIN
    RAISE NOTICE 'MCDR database initialized successfully at %', NOW();
END $$;
