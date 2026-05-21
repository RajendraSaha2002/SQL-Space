-- 1. Create the unified ledger
CREATE TABLE unified_threat_ledger (
    id SERIAL PRIMARY KEY,
    source_ip VARCHAR(50) NOT NULL,
    attack_layer INTEGER NOT NULL,
    payload TEXT,
    event_time TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);

CREATE TABLE allowed_devices (
    ip_address VARCHAR(50) PRIMARY KEY,
    device_name VARCHAR(100)
);

-- 2. Create the APT Correlation View
CREATE VIEW apt_view AS
SELECT 
    source_ip, 
    COUNT(DISTINCT attack_layer) as layers_attacked, 
    MAX(event_time) as last_seen
FROM 
    unified_threat_ledger
WHERE 
    event_time >= NOW() - INTERVAL '30 seconds'
GROUP BY 
    source_ip
HAVING 
    COUNT(DISTINCT attack_layer) > 1;