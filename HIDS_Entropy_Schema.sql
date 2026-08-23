

DROP VIEW IF EXISTS view_critical_entropy_anomalies;
DROP VIEW IF EXISTS view_hourly_entropy_stats;
DROP TABLE IF EXISTS entropy_telemetry_log CASCADE;

-- 1. High-Frequency Time-Series Telemetry Table
CREATE TABLE entropy_telemetry_log (
    telemetry_id BIGSERIAL PRIMARY KEY,S
    sample_timestamp TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP,
    shannon_entropy NUMERIC(6, 4) NOT NULL,    -- 0.0000 to 8.0000 bits/byte
    chi_square_stat NUMERIC(10, 2) NOT NULL,   -- Chi-Square uniformity metric
    sample_size INT NOT NULL,                  -- Number of jitter bytes sampled
    alert_level VARCHAR(16) NOT NULL,          -- 'NORMAL', 'WARNING', 'CRITICAL'
    mean_jitter_ns NUMERIC(8, 2) NOT NULL,     -- Mean CPU cycle jitter in nanoseconds
    is_anomaly BOOLEAN NOT NULL DEFAULT FALSE
);

-- Indices for fast time-series forensic filtering
CREATE INDEX idx_telemetry_timestamp ON entropy_telemetry_log(sample_timestamp DESC);
CREATE INDEX idx_telemetry_alert ON entropy_telemetry_log(alert_level);
CREATE INDEX idx_telemetry_anomaly ON entropy_telemetry_log(is_anomaly);

-- 2. Forensic View: Critical Anomaly Events (Drops in entropy or Chi-Square surges)
CREATE OR REPLACE VIEW view_critical_entropy_anomalies AS
SELECT 
    telemetry_id,
    sample_timestamp,
    shannon_entropy,
    chi_square_stat,
    alert_level,
    mean_jitter_ns
FROM entropy_telemetry_log
WHERE alert_level = 'CRITICAL' OR is_anomaly = TRUE
ORDER BY sample_timestamp DESC;

-- 3. Forensic View: Statistical Aggregate Summary
CREATE OR REPLACE VIEW view_hourly_entropy_stats AS
SELECT 
    date_trunc('hour', sample_timestamp) AS time_window,
    COUNT(*) AS total_samples,
    ROUND(AVG(shannon_entropy), 4) AS avg_shannon_entropy,
    ROUND(MIN(shannon_entropy), 4) AS min_shannon_entropy,
    ROUND(MAX(shannon_entropy), 4) AS max_shannon_entropy,
    ROUND(AVG(chi_square_stat), 2) AS avg_chi_square,
    COUNT(*) FILTER (WHERE is_anomaly = TRUE) AS anomaly_count
FROM entropy_telemetry_log
GROUP BY date_trunc('hour', sample_timestamp)
ORDER BY time_window DESC;