

-----------------------------------------------------------
-- DROP OLD OBJECTS
-----------------------------------------------------------

DROP VIEW IF EXISTS brute_force_alert;

DROP TABLE IF EXISTS login_attempts CASCADE;

-----------------------------------------------------------
-- CREATE TABLE
-----------------------------------------------------------

CREATE TABLE login_attempts
(
    attempt_id BIGSERIAL PRIMARY KEY,

    username VARCHAR(100) NOT NULL,

    password_hash VARCHAR(255) NOT NULL,

    source_ip INET NOT NULL,

    login_time TIMESTAMP NOT NULL,

    status VARCHAR(10) NOT NULL
        CHECK(status IN ('SUCCESS','FAILED'))
);

-----------------------------------------------------------
-- INDEXES
-----------------------------------------------------------

CREATE INDEX idx_username
ON login_attempts(username);

CREATE INDEX idx_source_ip
ON login_attempts(source_ip);

CREATE INDEX idx_login_time
ON login_attempts(login_time);

CREATE INDEX idx_status
ON login_attempts(status);

-----------------------------------------------------------
-- SAMPLE DATA
-----------------------------------------------------------

INSERT INTO login_attempts
(username,password_hash,source_ip,login_time,status)

VALUES

('alice','pass1','192.168.1.10','2026-08-03 09:00:00','FAILED'),
('alice','pass1','192.168.1.10','2026-08-03 09:01:00','FAILED'),
('alice','pass1','192.168.1.10','2026-08-03 09:02:00','FAILED'),
('alice','pass1','192.168.1.10','2026-08-03 09:03:00','FAILED'),
('alice','pass1','192.168.1.10','2026-08-03 09:04:00','FAILED'),
('alice','pass1','192.168.1.10','2026-08-03 09:05:00','FAILED'),
('alice','pass1','192.168.1.10','2026-08-03 09:06:00','SUCCESS'),

('bob','admin123','172.16.10.20','2026-08-03 10:00:00','FAILED'),
('charlie','admin123','172.16.10.20','2026-08-03 10:00:20','FAILED'),
('david','admin123','172.16.10.20','2026-08-03 10:00:40','FAILED'),
('eva','admin123','172.16.10.20','2026-08-03 10:01:00','FAILED'),
('frank','admin123','172.16.10.20','2026-08-03 10:01:20','FAILED'),
('grace','admin123','172.16.10.20','2026-08-03 10:01:40','FAILED'),
('henry','admin123','172.16.10.20','2026-08-03 10:02:00','FAILED'),
('ivan','admin123','172.16.10.20','2026-08-03 10:02:20','FAILED');

-----------------------------------------------------------
-- BRUTE FORCE ALERT VIEW
-----------------------------------------------------------

CREATE OR REPLACE VIEW brute_force_alert AS

WITH failed_attempts AS
(
SELECT

username,

source_ip,

login_time,

COUNT(*) OVER
(
PARTITION BY username,source_ip
ORDER BY login_time
RANGE BETWEEN INTERVAL '10 minutes' PRECEDING
AND CURRENT ROW
) AS failed_count

FROM login_attempts

WHERE status='FAILED'
)

SELECT *

FROM failed_attempts

WHERE failed_count>5;

-----------------------------------------------------------
-- BRUTE FORCE DETECTION
-----------------------------------------------------------

SELECT
'BRUTE FORCE DETECTION'
AS REPORT;

SELECT *

FROM brute_force_alert

ORDER BY login_time;

-----------------------------------------------------------
-- CREDENTIAL STUFFING
-----------------------------------------------------------

SELECT

'CREDENTIAL STUFFING'
AS REPORT;

SELECT

password_hash,

COUNT(*) AS total_attempts,

COUNT(DISTINCT username) AS affected_accounts,

ARRAY_AGG(DISTINCT username) AS usernames,

ARRAY_AGG(DISTINCT source_ip) AS attacking_ips

FROM login_attempts

WHERE status='FAILED'

GROUP BY password_hash

HAVING COUNT(DISTINCT username)>=5;

-----------------------------------------------------------
-- SUSPICIOUS IPS
-----------------------------------------------------------

SELECT

'SUSPICIOUS IP'

AS REPORT;

SELECT

source_ip,

COUNT(*) AS failed_attempts,

COUNT(DISTINCT username) AS targeted_users

FROM login_attempts

WHERE status='FAILED'

GROUP BY source_ip

HAVING

COUNT(*)>=5

AND

COUNT(DISTINCT username)>=3

ORDER BY failed_attempts DESC;

-----------------------------------------------------------
-- SUCCESS AFTER FAILURES
-----------------------------------------------------------

SELECT

'SUCCESS AFTER FAILURES'

AS REPORT;

WITH history AS
(

SELECT

username,

source_ip,

login_time,

status,

COUNT(*) FILTER
(
WHERE status='FAILED'
)

OVER
(
PARTITION BY username,source_ip
ORDER BY login_time
RANGE BETWEEN INTERVAL '10 minutes' PRECEDING
AND CURRENT ROW
)

AS failures

FROM login_attempts

)

SELECT *

FROM history

WHERE

status='SUCCESS'

AND failures>=5;

-----------------------------------------------------------
-- DAILY REPORT
-----------------------------------------------------------

SELECT

'DAILY REPORT'

AS REPORT;

SELECT

DATE(login_time)

AS report_date,

COUNT(*) AS total_attempts,

COUNT(*) FILTER
(
WHERE status='FAILED'
)

AS failed_attempts,

COUNT(*) FILTER
(
WHERE status='SUCCESS'
)

AS successful_logins,

COUNT(DISTINCT username)

AS unique_users,

COUNT(DISTINCT source_ip)

AS unique_ips

FROM login_attempts

GROUP BY DATE(login_time)

ORDER BY report_date;

-----------------------------------------------------------
-- TOP ATTACKING IPS
-----------------------------------------------------------

SELECT

'TOP ATTACKING IPS'

AS REPORT;

SELECT

source_ip,

COUNT(*) AS attacks,

COUNT(DISTINCT username) AS victims

FROM login_attempts

WHERE status='FAILED'

GROUP BY source_ip

ORDER BY attacks DESC

LIMIT 10;

-----------------------------------------------------------
-- DATABASE CONTENT
-----------------------------------------------------------

SELECT

'LOGIN ATTEMPTS TABLE'

AS REPORT;

SELECT *

FROM login_attempts

ORDER BY login_time;

-----------------------------------------------------------
-- END OF SCRIPT
-----------------------------------------------------------

SELECT

'PROJECT EXECUTED SUCCESSFULLY'

AS STATUS;