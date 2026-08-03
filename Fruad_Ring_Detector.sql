
-- Step 1: Create Graph Schema (Accounts, Devices/IPs, Transactions)
-- ----------------------------------------------------------------------------
DROP TABLE IF EXISTS transactions CASCADE;
DROP TABLE IF EXISTS account_devices CASCADE;
DROP TABLE IF EXISTS accounts CASCADE;

CREATE TABLE accounts (
    account_id INT PRIMARY KEY,
    account_holder TEXT NOT NULL,
    created_at TIMESTAMPTZ DEFAULT clock_timestamp()
);

CREATE TABLE account_devices (
    account_id INT REFERENCES accounts(account_id),
    device_fingerprint TEXT NOT NULL,
    ip_address INET NOT NULL,
    PRIMARY KEY (account_id, device_fingerprint)
);

CREATE TABLE transactions (
    transaction_id SERIAL PRIMARY KEY,
    sender_id INT REFERENCES accounts(account_id),
    receiver_id INT REFERENCES accounts(account_id),
    amount NUMERIC(12, 2) NOT NULL,
    tx_time TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()
);

-- ----------------------------------------------------------------------------
-- Step 2: Seed Graph Data with Fraud Rings & AML Patterns
-- ----------------------------------------------------------------------------
-- 1. Create Accounts (100-108)
INSERT INTO accounts (account_id, account_holder) VALUES
(100, 'Alice (Mule)'),
(101, 'Bob (Mule)'),
(102, 'Charlie (Mule)'),
(103, 'David (Consolidator)'),
(104, 'Eve (Legit)'),
(105, 'Frank (Legit)'),
(106, 'Shell Corp A'),
(107, 'Shell Corp B'),
(108, 'Shell Corp C');

-- 2. Device/IP Fingerprints (Fraud Ring Shares Same Device/IP)
INSERT INTO account_devices (account_id, device_fingerprint, ip_address) VALUES
(100, 'DEV_FINGERPRINT_X99', '198.51.100.45'),
(101, 'DEV_FINGERPRINT_X99', '198.51.100.45'), -- Shared Device/IP!
(102, 'DEV_FINGERPRINT_X99', '198.51.100.45'), -- Shared Device/IP!
(103, 'DEV_FINGERPRINT_Y88', '198.51.100.99'),
(104, 'DEV_CLEAN_001',       '203.0.113.10'),
(105, 'DEV_CLEAN_002',       '203.0.113.20'),
(106, 'DEV_SHELL_99',        '198.51.100.77'),
(107, 'DEV_SHELL_99',        '198.51.100.77'), -- Shared Device/IP!
(108, 'DEV_SHELL_99',        '198.51.100.77'); -- Shared Device/IP!

-- 3. Seed Transactions
-- Scenario A: Circular Transfer Ring (106 -> 107 -> 108 -> 106)
INSERT INTO transactions (sender_id, receiver_id, amount, tx_time) VALUES
(106, 107, 10000.00, '2024-01-15 10:00:00'::timestamptz),
(107, 108,  9800.00, '2024-01-15 10:15:00'::timestamptz),
(108, 106,  9600.00, '2024-01-15 10:30:00'::timestamptz);

-- Scenario B: Rapid Fund Consolidation (Mules 100, 101, 102 -> Consolidator 103)
INSERT INTO transactions (sender_id, receiver_id, amount, tx_time) VALUES
(100, 103, 5000.00, '2024-01-15 11:00:00'::timestamptz),
(101, 103, 4900.00, '2024-01-15 11:05:00'::timestamptz),
(102, 103, 5100.00, '2024-01-15 11:10:00'::timestamptz);

-- Scenario C: Legit Transactions
INSERT INTO transactions (sender_id, receiver_id, amount, tx_time) VALUES
(104, 105, 150.00, '2024-01-15 12:00:00'::timestamptz);

-- ----------------------------------------------------------------------------
-- Analysis 1: Graph Traversal via Recursive CTE for Cyclic Fraud Rings (A -> B -> C -> A)
-- Traverses transfer paths up to depth 5 to detect closed circular loops.
-- ----------------------------------------------------------------------------
WITH RECURSIVE transfer_paths AS (
    -- Anchor Member: Initial transfers
    SELECT 
        sender_id AS root_sender,
        sender_id,
        receiver_id,
        amount,
        tx_time,
        ARRAY[sender_id, receiver_id] AS path,
        1 AS depth,
        false AS is_cycle
    FROM transactions

    UNION ALL

    -- Recursive Member: Extend path to next transaction
    SELECT 
        p.root_sender,
        t.sender_id,
        t.receiver_id,
        t.amount,
        t.tx_time,
        p.path || t.receiver_id,
        p.depth + 1,
        (t.receiver_id = p.root_sender) AS is_cycle
    FROM transactions t
    JOIN transfer_paths p ON t.sender_id = p.receiver_id
    WHERE NOT (t.receiver_id = ANY(p.path)) OR (t.receiver_id = p.root_sender)
      AND p.is_cycle = false
      AND p.depth < 5
      AND t.tx_time >= p.tx_time -- Logical time sequence
)
SELECT 
    root_sender AS fraud_ring_start_account,
    array_to_string(path, ' -> ') AS cyclic_path,
    depth AS loop_length,
    'CRITICAL: Circular Fund Routing / Money Laundering Ring Detected' AS threat_type
FROM transfer_paths
WHERE is_cycle = true;

-- ----------------------------------------------------------------------------
-- Analysis 2: Shared Device / IP Fingerprint Clustering
-- Identifies groups of distinct accounts operating off identical hardware or IPs.
-- ----------------------------------------------------------------------------
SELECT 
    d.device_fingerprint,
    d.ip_address,
    COUNT(DISTINCT d.account_id) AS linked_accounts_count,
    ARRAY_AGG(DISTINCT a.account_holder) AS linked_account_holders,
    'HIGH: Multi-Account Shared Hardware Infrastructure Cluster' AS threat_type
FROM account_devices d
JOIN accounts a ON d.account_id = a.account_id
GROUP BY d.device_fingerprint, d.ip_address
HAVING COUNT(DISTINCT d.account_id) > 1;

-- ----------------------------------------------------------------------------
-- Analysis 3: Rapid Fund Consolidation (Fan-In Pattern)
-- Identifies central aggregator accounts receiving transfers from multiple mules in a short timeframe.
-- ----------------------------------------------------------------------------
SELECT 
    receiver_id AS aggregator_account_id,
    a.account_holder AS aggregator_name,
    COUNT(DISTINCT sender_id) AS distinct_mule_senders,
    SUM(amount) AS total_consolidated_amount,
    MIN(tx_time) AS consolidation_start,
    MAX(tx_time) AS consolidation_end,
    'HIGH: Rapid Fund Consolidation / Fan-In Mule Aggregation' AS threat_type
FROM transactions t
JOIN accounts a ON t.receiver_id = a.account_id
GROUP BY receiver_id, a.account_holder
HAVING COUNT(DISTINCT sender_id) >= 3;