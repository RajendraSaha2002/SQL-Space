

-- Step 1.1: Create Login Attempts Schema
DROP TABLE IF EXISTS login_attempts CASCADE;

CREATE TABLE login_attempts (
    attempt_id SERIAL PRIMARY KEY,
    username TEXT NOT NULL,
    ip_address INET NOT NULL,
    attempt_time TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    status TEXT NOT NULL CHECK (status IN ('SUCCESS', 'FAILED')),
    password_hash_attempt TEXT NOT NULL
);

-- Step 1.2: Seed Simulated Data for S13
DO $$
DECLARE
    v_base TIMESTAMPTZ := clock_timestamp() - INTERVAL '30 minutes';
BEGIN
    -- Normal User Activity
    INSERT INTO login_attempts (username, ip_address, attempt_time, status, password_hash_attempt) VALUES
    ('alice', '192.168.1.10', v_base + INTERVAL '1 min', 'SUCCESS', 'hash_alice_secret'),
    ('bob',   '192.168.1.11', v_base + INTERVAL '2 min', 'SUCCESS', 'hash_bob_secret');

    -- Scenario A: Brute-Force Attack against 'victim_user' (>5 failures in 5 mins)
    INSERT INTO login_attempts (username, ip_address, attempt_time, status, password_hash_attempt) VALUES
    ('victim_user', '10.0.0.50', v_base + INTERVAL '10 min 00 sec', 'FAILED', 'pass1'),
    ('victim_user', '10.0.0.50', v_base + INTERVAL '10 min 30 sec', 'FAILED', 'pass2'),
    ('victim_user', '10.0.0.50', v_base + INTERVAL '11 min 00 sec', 'FAILED', 'pass3'),
    ('victim_user', '10.0.0.50', v_base + INTERVAL '11 min 45 sec', 'FAILED', 'pass4'),
    ('victim_user', '10.0.0.50', v_base + INTERVAL '12 min 15 sec', 'FAILED', 'pass5'),
    ('victim_user', '10.0.0.50', v_base + INTERVAL '12 min 50 sec', 'FAILED', 'pass6');

    -- Scenario B: Credential Stuffing Attack (Same password across multiple usernames)
    INSERT INTO login_attempts (username, ip_address, attempt_time, status, password_hash_attempt) VALUES
    ('user_01', '172.16.0.99', v_base + INTERVAL '20 min 00 sec', 'FAILED', 'leaked_p@ssword_2024'),
    ('user_02', '172.16.0.99', v_base + INTERVAL '20 min 10 sec', 'FAILED', 'leaked_p@ssword_2024'),
    ('user_03', '172.16.0.99', v_base + INTERVAL '20 min 20 sec', 'FAILED', 'leaked_p@ssword_2024'),
    ('user_04', '172.16.0.99', v_base + INTERVAL '20 min 30 sec', 'FAILED', 'leaked_p@ssword_2024'),
    ('user_05', '172.16.0.99', v_base + INTERVAL '20 min 40 sec', 'FAILED', 'leaked_p@ssword_2024');
END $$;

-- ----------------------------------------------------------------------------
-- S13 Analysis 1: Sliding Window Brute-Force Detection (RANGE Frame)
-- ----------------------------------------------------------------------------
SELECT '=== S13: BRUTE-FORCE DETECTED (SLIDING WINDOW) ===' AS detection_module;

WITH rolling_window_analysis AS (
    SELECT 
        attempt_id,
        username,
        ip_address,
        attempt_time,
        status,
        COUNT(*) FILTER (WHERE status = 'FAILED') OVER (
            PARTITION BY username
            ORDER BY EXTRACT(EPOCH FROM attempt_time)
            RANGE BETWEEN 300 PRECEDING AND CURRENT ROW
        ) AS failed_attempts_in_5min_window
    FROM login_attempts
)
SELECT 
    attempt_id,
    username,
    ip_address,
    attempt_time,
    failed_attempts_in_5min_window,
    'ALERT: Account under targeted Brute-Force attack!' AS threat_flag
FROM rolling_window_analysis
WHERE failed_attempts_in_5min_window > 4
ORDER BY attempt_time;

-- ----------------------------------------------------------------------------
-- S13 Analysis 2: Credential-Stuffing Detection (GROUP BY Pattern)
-- ----------------------------------------------------------------------------
SELECT '=== S13: CREDENTIAL STUFFING DETECTED ===' AS detection_module;

SELECT 
    password_hash_attempt,
    COUNT(DISTINCT username) AS targeted_usernames_count,
    COUNT(DISTINCT ip_address) AS source_ips_count,
    ARRAY_AGG(DISTINCT username) AS targeted_users,
    MIN(attempt_time) AS attack_started_at,
    MAX(attempt_time) AS attack_ended_at,
    'CRITICAL: Credential Stuffing Attack Detected' AS threat_flag
FROM login_attempts
WHERE status = 'FAILED'
GROUP BY password_hash_attempt
HAVING COUNT(DISTINCT username) >= 3
ORDER BY targeted_usernames_count DESC;


-- ============================================================================
-- SECTION 2: S14 - STATISTICAL UEBA ANOMALOUS ACCESS DETECTOR
-- ============================================================================

-- Step 2.1: Create User Activity Stats Schema
DROP TABLE IF EXISTS user_query_daily_stats CASCADE;

CREATE TABLE user_query_daily_stats (
    stat_id SERIAL PRIMARY KEY,
    username TEXT NOT NULL,
    activity_date DATE NOT NULL,
    total_query_count INT NOT NULL,
    off_hours_queries INT NOT NULL,
    tables_accessed_count INT NOT NULL
);

-- Step 2.2: Seed Baseline Behavioral Data & Compromised Account Event for S14
DO $$
DECLARE
    v_date DATE;
    i INT;
BEGIN
    FOR i IN 1..30 LOOP
        v_date := CURRENT_DATE - (31 - i);

        -- 'analyst_john' baseline (~100 queries/day)
        INSERT INTO user_query_daily_stats (username, activity_date, total_query_count, off_hours_queries, tables_accessed_count)
        VALUES ('analyst_john', v_date, 95 + (i % 10), 1 + (i % 2), 4 + (i % 2));

        -- 'dev_sarah' baseline (~50 queries/day)
        INSERT INTO user_query_daily_stats (username, activity_date, total_query_count, off_hours_queries, tables_accessed_count)
        VALUES ('dev_sarah', v_date, 48 + (i % 8), 0, 3);
    END LOOP;

    -- SIMULATED COMPROMISED ACCOUNT (Current Date)
    -- Spike: 1,500 queries vs historical ~100
    INSERT INTO user_query_daily_stats (username, activity_date, total_query_count, off_hours_queries, tables_accessed_count)
    VALUES ('analyst_john', CURRENT_DATE, 1500, 320, 25);
END $$;

-- ----------------------------------------------------------------------------
-- S14 Analysis: Statistical Baseline & Z-Score Anomaly Detection
-- Formula: Z = (X - μ) / σ
-- Flags account deviations exceeding 3 standard deviations (Z >= 3.0)
-- ----------------------------------------------------------------------------
SELECT '=== S14: STATISTICAL UEBA ANOMALY REPORT (Z-SCORE) ===' AS detection_module;

WITH user_statistical_baselines AS (
    SELECT 
        username,
        activity_date,
        total_query_count,
        off_hours_queries,
        tables_accessed_count,
        AVG(total_query_count) OVER (
            PARTITION BY username 
            ORDER BY activity_date 
            ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING
        ) AS avg_query_count,
        COALESCE(STDDEV(total_query_count) OVER (
            PARTITION BY username 
            ORDER BY activity_date 
            ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING
        ), 1) AS stddev_query_count
    FROM user_query_daily_stats
),
z_score_calculations AS (
    SELECT 
        username,
        activity_date,
        total_query_count,
        ROUND(avg_query_count::numeric, 2) AS historical_avg_queries,
        ROUND(stddev_query_count::numeric, 2) AS historical_stddev,
        ROUND(
            ((total_query_count - avg_query_count) / NULLIF(stddev_query_count, 0))::numeric, 
            2
        ) AS z_score
    FROM user_statistical_baselines
    WHERE avg_query_count IS NOT NULL
)
SELECT 
    username,
    activity_date,
    total_query_count AS current_day_queries,
    historical_avg_queries,
    historical_stddev,
    z_score,
    CASE 
        WHEN z_score >= 3.0 THEN 'CRITICAL ANOMALY: Possible Compromised Account (Z-score >= 3.0)'
        WHEN z_score >= 2.0 THEN 'WARNING: Moderate Behavioural Deviation (Z-score >= 2.0)'
        ELSE 'NORMAL: Within Expected Baseline'
    END AS ueba_threat_assessment
FROM z_score_calculations
WHERE activity_date = CURRENT_DATE OR z_score >= 2.0
ORDER BY z_score DESC;