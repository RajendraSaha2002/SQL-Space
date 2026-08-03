
-- Step 1: Create Query Audit Log Table & Threat Findings Table
-- ----------------------------------------------------------------------------
DROP TABLE IF EXISTS sqli_findings CASCADE;
DROP TABLE IF EXISTS query_audit_log CASCADE;

CREATE TABLE query_audit_log (
    log_id SERIAL PRIMARY KEY,
    logged_at TIMESTAMPTZ DEFAULT clock_timestamp(),
    db_user TEXT NOT NULL DEFAULT CURRENT_USER,
    client_ip INET DEFAULT '127.0.0.1'::inet,
    query_text TEXT NOT NULL
);

CREATE TABLE sqli_findings (
    finding_id SERIAL PRIMARY KEY,
    log_id INT REFERENCES query_audit_log(log_id) ON DELETE CASCADE,
    detected_at TIMESTAMPTZ DEFAULT clock_timestamp(),
    db_user TEXT NOT NULL,
    threat_score INT NOT NULL,
    risk_level TEXT NOT NULL,
    detected_signatures TEXT[] NOT NULL,
    raw_query TEXT NOT NULL
);

-- ----------------------------------------------------------------------------
-- Step 2: Create Core Threat Detection Engine Function
-- Analyzes text using Regular Expressions (UNION, Tautologies, Comments, Slept Time, Stacked Statements)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION analyze_query_for_sqli(p_log_id INT, p_user TEXT, p_query TEXT)
RETURNS INT AS $$
DECLARE
    v_score INT := 0;
    v_signatures TEXT[] := ARRAY[]::TEXT[];
    v_risk_level TEXT := 'LOW';
BEGIN
    -- Pattern 1: UNION-based Injection Patterns
    IF p_query ~* 'UNION\s+(ALL\s+)?SELECT' THEN
        v_score := v_score + 40;
        v_signatures := array_append(v_signatures, 'UNION_BASED_INJECTION');
    END IF;

    -- Pattern 2: Tautology / Boolean-based Injection (e.g., OR 1=1, OR 'a'='a', 1=1)
    IF p_query ~* '(\bOR\b|\bAND\b)\s+[\''"]?(\w+)[\''"]?\s*=\s*[\''"]?\2[\''"]?' OR p_query ~* '\bOR\s+1\s*=\s*1\b' THEN
        v_score := v_score + 35;
        v_signatures := array_append(v_signatures, 'TAUTOLOGY_BOOLEAN_INJECTION');
    END IF;

    -- Pattern 3: Comment-based Evasion (-- line comments or /* */ block comments)
    IF p_query ~* '(--|/\*|\*/|#)' THEN
        v_score := v_score + 20;
        v_signatures := array_append(v_signatures, 'COMMENT_EVASION_PATTERN');
    END IF;

    -- Pattern 4: Time-based Blind Indicators (pg_sleep calls or benchmark functions)
    IF p_query ~* '(pg_sleep\s*\(|sleep\s*\(|generate_series\s*\()' THEN
        v_score := v_score + 50;
        v_signatures := array_append(v_signatures, 'TIME_BASED_BLIND_INDICATOR');
    END IF;

    -- Pattern 5: Stacked Queries (Multiple statement execution via semicolon delimiter)
    IF p_query ~* ';\s*(SELECT|INSERT|UPDATE|DELETE|DROP|ALTER|CREATE|TRUNCATE|GRANT)' THEN
        v_score := v_score + 30;
        v_signatures := array_append(v_signatures, 'STACKED_QUERY_ATTEMPT');
    END IF;

    -- Calculate Risk Level Category based on total threat score
    IF v_score >= 50 THEN
        v_risk_level := 'CRITICAL';
    ELSIF v_score >= 30 THEN
        v_risk_level := 'HIGH';
    ELSIF v_score > 0 THEN
        v_risk_level := 'MEDIUM';
    ELSE
        v_risk_level := 'SAFE';
    END IF;

    -- Store findings if threat score indicates malicious indicators
    IF v_score > 0 THEN
        INSERT INTO sqli_findings (log_id, db_user, threat_score, risk_level, detected_signatures, raw_query)
        VALUES (p_log_id, p_user, v_score, v_risk_level, v_signatures, p_query);
    END IF;

    RETURN v_score;
END;
$$ LANGUAGE plpgsql;

-- ----------------------------------------------------------------------------
-- Step 3: Trigger to Automatically Audit Incoming Queries Real-time
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION trg_audit_sqli_detector()
RETURNS TRIGGER AS $$
BEGIN
    PERFORM analyze_query_for_sqli(NEW.log_id, NEW.db_user, NEW.query_text);
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_detect_sqli_after_log
AFTER INSERT ON query_audit_log
FOR EACH ROW
EXECUTE FUNCTION trg_audit_sqli_detector();

-- ----------------------------------------------------------------------------
-- Step 4: Populate Audit Log with Realistic Safe & Malicious Queries
-- ----------------------------------------------------------------------------

-- Safe Query 1
INSERT INTO query_audit_log (db_user, query_text) 
VALUES ('app_user', 'SELECT id, username, email FROM users WHERE id = 42;');

-- Safe Query 2
INSERT INTO query_audit_log (db_user, query_text) 
VALUES ('report_user', 'SELECT COUNT(*) FROM orders WHERE status = ''COMPLETED'';');

-- Attack 1: Tautology Injection (OR 1=1)
INSERT INTO query_audit_log (db_user, query_text) 
VALUES ('web_client', 'SELECT * FROM users WHERE username = ''admin'' OR ''1''=''1'';');

-- Attack 2: UNION-based Injection + Comment Evasion
INSERT INTO query_audit_log (db_user, query_text) 
VALUES ('guest_user', 'SELECT * FROM products WHERE category = ''electronics'' UNION SELECT username, password FROM users --');

-- Attack 3: Time-Based Blind Injection (pg_sleep)
INSERT INTO query_audit_log (db_user, query_text) 
VALUES ('api_gateway', 'SELECT * FROM customers WHERE id = 100 AND pg_sleep(5);');

-- Attack 4: Stacked Query Execution (Multi-Statement Execution)
INSERT INTO query_audit_log (db_user, query_text) 
VALUES ('web_client', 'SELECT * FROM items WHERE id = 1; DROP TABLE users;--');

-- ----------------------------------------------------------------------------
-- Step 5: Forensics Report & Security Analysis Output
-- ----------------------------------------------------------------------------

-- Report 1: Overall Findings Summary
SELECT 
    finding_id,
    log_id,
    db_user,
    threat_score,
    risk_level,
    array_to_string(detected_signatures, ', ') AS signatures,
    raw_query
FROM sqli_findings
ORDER BY threat_score DESC;

-- Report 2: Audit Logs vs Findings Comparison
SELECT 
    l.log_id,
    l.logged_at,
    l.db_user,
    COALESCE(f.risk_level, 'SAFE') AS status,
    COALESCE(f.threat_score, 0) AS threat_score,
    l.query_text
FROM query_audit_log l
LEFT JOIN sqli_findings f ON l.log_id = f.log_id
ORDER BY l.log_id ASC;