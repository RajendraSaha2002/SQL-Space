
CREATE TABLE IF NOT EXISTS soc_alerts (
    id SERIAL PRIMARY KEY,
    source_ip VARCHAR(45) NOT NULL,
    alert_type VARCHAR(100) NOT NULL,
    severity VARCHAR(20) NOT NULL, -- 'CRITICAL', 'HIGH', 'MEDIUM', 'LOW'
    description TEXT NOT NULL,
    detected_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP
);

-- 3. Firewall Rules Table
CREATE TABLE IF NOT EXISTS firewall_rules (
    id SERIAL PRIMARY KEY,
    rule_name VARCHAR(100) NOT NULL,
    direction VARCHAR(10) NOT NULL, -- 'INBOUND', 'OUTBOUND'
    ip_cidr VARCHAR(45) NOT NULL,
    port_range VARCHAR(20) NOT NULL,
    action VARCHAR(10) NOT NULL,    -- 'DROP', 'ACCEPT'
    is_enabled BOOLEAN DEFAULT TRUE,
    updated_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP
);

-- 4. Database Query Log (With SQL Injection Detection)
CREATE TABLE IF NOT EXISTS query_logs (
    id SERIAL PRIMARY KEY,
    db_user VARCHAR(50) NOT NULL,
    client_ip VARCHAR(45) NOT NULL,
    raw_query TEXT NOT NULL,
    is_sqli_suspect BOOLEAN DEFAULT FALSE,
    threat_pattern VARCHAR(100),
    executed_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP
);

-- ====================================================================
-- SEED SAMPLE DATA (For Instant Live Testing)
-- ====================================================================
INSERT INTO firewall_rules (rule_name, direction, ip_cidr, port_range, action, is_enabled) VALUES
('Block Russian Tor Exit Nodes', 'INBOUND', '185.220.101.0/24', 'ANY', 'DROP', TRUE),
('Allow Production API Gateway', 'INBOUND', '10.0.4.0/24', '443', 'ACCEPT', TRUE),
('Block Known Mirai Botnet', 'INBOUND', '45.154.255.0/24', '23, 2323', 'DROP', TRUE),
('SSH Internal Management Only', 'INBOUND', '192.168.1.0/24', '22', 'ACCEPT', TRUE),
('Block Outbound CobaltStrike C2', 'OUTBOUND', '198.51.100.23/32', '8080, 4444', 'DROP', FALSE);

INSERT INTO soc_alerts (source_ip, alert_type, severity, description) VALUES
('194.26.29.112', 'SSH Brute Force', 'HIGH', 'Over 140 failed root attempts in 60 seconds'),
('185.220.101.4', 'Port Sweep Detected', 'MEDIUM', 'Sequential SYN scan across ports 1-1024'),
('45.154.255.89', 'SQLi Exploitation Attempt', 'CRITICAL', 'Tautology payload injected into /login endpoint'),
('10.0.0.15', 'Privilege Escalation', 'CRITICAL', 'Unauthorized sudoers file write detected');

INSERT INTO query_logs (db_user, client_ip, raw_query, is_sqli_suspect, threat_pattern) VALUES
('app_web', '192.168.1.50', 'SELECT id, username FROM users WHERE active = 1', FALSE, NULL),
('attacker_ip', '45.154.255.89', 'SELECT * FROM users WHERE user_id = 1 OR 1=1--', TRUE, 'TAUTOLOGY OR 1=1'),
('app_web', '192.168.1.50', 'SELECT product_name, price FROM items WHERE category = ''electronics''', FALSE, NULL),
('attacker_ip', '194.26.29.112', 'SELECT username, password FROM admin UNION SELECT 1, version()--', TRUE, 'UNION BASED INJECTION'),
('service_billing', '10.0.4.12', 'UPDATE balances SET credits = credits + 10 WHERE user_id = 55', FALSE, NULL),
('attacker_ip', '185.220.101.4', 'SELECT * FROM orders WHERE id = 1; WAITFOR DELAY ''0:0:5''--', TRUE, 'TIME-BASED BLIND SQLi');