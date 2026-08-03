

-- Step 0: Ensure the extension is enabled
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;

-- ----------------------------------------------------------------------------
-- Step 1: Create Sample Roles & Schema for Realistic Activity Simulation
-- ----------------------------------------------------------------------------
DO $$ 
BEGIN
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'forensic_analyst') THEN
        CREATE ROLE forensic_analyst WITH LOGIN PASSWORD 'analyst_pass';
    END IF;
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'app_user') THEN
        CREATE ROLE app_user WITH LOGIN PASSWORD 'app_pass';
    END IF;
END $$;

DROP TABLE IF EXISTS sensitive_customer_data CASCADE;
CREATE TABLE sensitive_customer_data (
    id SERIAL PRIMARY KEY,
    name TEXT,
    ssn TEXT,
    credit_card TEXT,
    balance NUMERIC(12, 2)
);

-- Seed table with sample rows
INSERT INTO sensitive_customer_data (name, ssn, credit_card, balance)
SELECT 
    'Customer ' || i, 
    '999-00-' || LPAD(i::text, 4, '0'), 
    '4111-2222-3333-' || LPAD(i::text, 4, '0'), 
    (random() * 10000)::numeric(12,2)
FROM generate_series(1, 100) AS i;

-- Grants for realistic activity simulation
GRANT SELECT ON sensitive_customer_data TO app_user;

-- ----------------------------------------------------------------------------
-- Step 2: Simulate Normal and Suspicious Query Workloads
-- ----------------------------------------------------------------------------
-- Reset pg_stat_statements metrics to establish a baseline for analysis
SELECT pg_stat_statements_reset();

-- Normal Query Activity
SELECT name, balance FROM sensitive_customer_data WHERE id = 10;
SELECT name, balance FROM sensitive_customer_data WHERE id = 25;

-- Suspicious Activity 1: Mass Exfiltration (SELECT *)
SELECT * FROM sensitive_customer_data;

-- Suspicious Activity 2: Destructive DDL Attempts (DROP / TRUNCATE)
DO $$
BEGIN
    EXECUTE 'TRUNCATE TABLE sensitive_customer_data';
EXCEPTION WHEN OTHERS THEN NULL;
END $$;

DO $$
BEGIN
    EXECUTE 'DROP TABLE sensitive_customer_data';
EXCEPTION WHEN OTHERS THEN NULL;
END $$;

-- Suspicious Activity 3: Privilege Escalation Attempts (GRANT)
DO $$
BEGIN
    EXECUTE 'GRANT ALL PRIVILEGES ON TABLE sensitive_customer_data TO app_user';
EXCEPTION WHEN OTHERS THEN NULL;
END $$;

-- ----------------------------------------------------------------------------
-- Step 3: Forensics Toolkit Views
-- ----------------------------------------------------------------------------

-- View A: Active Real-time Connection & WAL/Activity Monitor
CREATE OR REPLACE VIEW forensic_active_timeline AS
SELECT 
    a.pid,
    a.usename AS database_user,
    a.client_addr AS client_ip,
    a.application_name,
    a.state,
    a.backend_start,
    a.xact_start,
    a.query_start,
    a.state_change,
    a.query,
    pg_current_wal_lsn() AS current_wal_lsn
FROM pg_stat_activity a
WHERE a.pid <> pg_backend_pid();

-- View B: Historical Forensic Query Analysis with Threat Flagging
CREATE OR REPLACE VIEW forensic_query_analysis AS
SELECT 
    r.rolname AS database_user,
    d.datname AS database_name,
    s.queryid,
    s.query,
    s.calls,
    s.rows AS total_rows_returned,
    ROUND((s.total_exec_time)::numeric, 2) AS total_exec_time_ms,
    ROUND((s.mean_exec_time)::numeric, 2) AS mean_exec_time_ms,
    -- WAL Metrics (Available in PostgreSQL 13+)
    s.wal_records,
    s.wal_fpi AS wal_full_page_images,
    ROUND((s.wal_bytes / 1024.0 / 1024.0)::numeric, 4) AS wal_generated_mb,
    -- Anomaly & Suspicious Pattern Detection
    CASE 
        WHEN s.query ILIKE '%DROP%' OR s.query ILIKE '%TRUNCATE%' 
            THEN 'HIGH SEVERITY: Destructive Statement Detected'
        WHEN s.query ILIKE '%GRANT%' OR s.query ILIKE '%ALTER ROLE%' OR s.query ILIKE '%CREATE ROLE%'
            THEN 'HIGH SEVERITY: Privilege Escalation Attempt'
        WHEN (s.query ILIKE '%SELECT *%' OR s.query ILIKE 'SELECT%') AND s.rows > 50
            THEN 'MEDIUM SEVERITY: Mass Data Exfiltration Pattern'
        ELSE 'LOW SEVERITY: Standard Query'
    END AS threat_level
FROM pg_stat_statements s
JOIN pg_roles r ON s.userid = r.oid
JOIN pg_database d ON s.dbid = d.oid
ORDER BY 
    CASE 
        WHEN s.query ILIKE '%DROP%' OR s.query ILIKE '%TRUNCATE%' THEN 1
        WHEN s.query ILIKE '%GRANT%' OR s.query ILIKE '%ALTER ROLE%' THEN 2
        WHEN (s.query ILIKE '%SELECT *%' OR s.query ILIKE 'SELECT%') AND s.rows > 50 THEN 3
        ELSE 4
    END, 
    s.calls DESC;

-- View C: Per-Role Behavioral Query Fingerprints
CREATE OR REPLACE VIEW forensic_role_fingerprints AS
SELECT 
    r.rolname AS database_user,
    COUNT(DISTINCT s.queryid) AS unique_queries_executed,
    SUM(s.calls) AS total_query_calls,
    SUM(s.rows) AS total_rows_impacted,
    ROUND(SUM(s.total_exec_time)::numeric, 2) AS total_cpu_time_ms,
    ROUND(SUM(s.wal_bytes / 1024.0 / 1024.0)::numeric, 4) AS total_wal_mb_generated,
    COUNT(*) FILTER (WHERE s.query ILIKE '%DROP%' OR s.query ILIKE '%TRUNCATE%') AS destructive_attempts,
    COUNT(*) FILTER (WHERE s.query ILIKE '%GRANT%' OR s.query ILIKE '%ALTER ROLE%') AS privilege_escalation_attempts
FROM pg_stat_statements s
JOIN pg_roles r ON s.userid = r.oid
GROUP BY r.rolname
ORDER BY total_query_calls DESC;

-- ----------------------------------------------------------------------------
-- Step 4: Execute Forensic Reports & Display Findings
-- ----------------------------------------------------------------------------

-- Report 1: Active Connection/WAL Timeline
SELECT * FROM forensic_active_timeline;

-- Report 2: Suspicious Query Activity & Anomaly Detection Flags
SELECT 
    database_user, 
    threat_level, 
    calls, 
    total_rows_returned, 
    wal_generated_mb, 
    query 
FROM forensic_query_analysis;

-- Report 3: Per-Role Query Fingerprints Summary
SELECT * FROM forensic_role_fingerprints;