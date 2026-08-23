

DROP VIEW IF EXISTS view_invariant_escrow_safety;
DROP VIEW IF EXISTS view_invariant_token_conservation;
DROP TABLE IF EXISTS transaction_ledger CASCADE;
DROP TABLE IF EXISTS contract_accounts CASCADE;

-- 1. Contract State Store: Each contract is a row; storage is a JSONB key-value map
CREATE TABLE contract_accounts (
    address VARCHAR(42) PRIMARY KEY,
    contract_name VARCHAR(64) NOT NULL,
    bytecode TEXT NOT NULL,
    storage JSONB NOT NULL DEFAULT '{}'::jsonb,
    nonce INT NOT NULL DEFAULT 0,
    updated_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP
);

-- 2. Immutable Transaction History with State Diffs & Gas Metering
CREATE TABLE transaction_ledger (
    tx_id SERIAL PRIMARY KEY,
    contract_address VARCHAR(42) REFERENCES contract_accounts(address) ON DELETE CASCADE,
    caller INT NOT NULL,
    calldata JSONB NOT NULL,
    gas_limit INT NOT NULL,
    gas_used INT NOT NULL,
    status VARCHAR(16) NOT NULL, -- 'SUCCESS', 'REVERT', 'OUT_OF_GAS'
    storage_before JSONB NOT NULL,
    storage_after JSONB NOT NULL,
    executed_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP
);

CREATE INDEX idx_tx_contract ON transaction_ledger(contract_address);
CREATE INDEX idx_tx_status ON transaction_ledger(status);

-- ============================================================================
-- FORMAL INVARIANT VERIFICATION VIEWS (Post-Hoc Model Checking)
-- ============================================================================

-- INVARIANT 1: Token Conservation Property
-- Formula: For all states S, Sum(Balances) == TotalSupply
CREATE OR REPLACE VIEW view_invariant_token_conservation AS
SELECT 
    t.tx_id,
    t.contract_address,
    t.status,
    (t.storage_after->>'0')::NUMERIC AS total_supply,
    COALESCE((
        SELECT SUM(value::NUMERIC) 
        FROM jsonb_each_text(t.storage_after) 
        WHERE key != '0' -- Key '0' is reserved for totalSupply
    ), 0) AS calculated_sum_of_balances,
    CASE 
        WHEN (t.storage_after->>'0')::NUMERIC = COALESCE((
            SELECT SUM(value::NUMERIC) 
            FROM jsonb_each_text(t.storage_after) 
            WHERE key != '0'
        ), 0) THEN 'INVARIANT_HOLDS'
        ELSE 'VIOLATION_DETECTED'
    END AS invariant_status
FROM transaction_ledger t
JOIN contract_accounts c ON t.contract_address = c.address
WHERE c.contract_name = 'ERC20_Token' AND t.status = 'SUCCESS';

-- INVARIANT 2: Escrow Safety & Solvency Property
-- Formula: locked_amount >= 0 AND (if is_settled == 1 then locked_amount == 0)
CREATE OR REPLACE VIEW view_invariant_escrow_safety AS
SELECT 
    t.tx_id,
    t.contract_address,
    t.status,
    (t.storage_after->>'0')::NUMERIC AS locked_amount,
    (t.storage_after->>'3')::INT AS is_settled,
    CASE 
        WHEN (t.storage_after->>'0')::NUMERIC < 0 THEN 'VIOLATION: NEGATIVE_BALANCE'
        WHEN (t.storage_after->>'3')::INT = 1 AND (t.storage_after->>'0')::NUMERIC != 0 THEN 'VIOLATION: FUNDS_LOCKED_AFTER_SETTLEMENT'
        ELSE 'INVARIANT_HOLDS'
    END AS invariant_status
FROM transaction_ledger t
JOIN contract_accounts c ON t.contract_address = c.address
WHERE c.contract_name = 'Escrow_Contract' AND t.status = 'SUCCESS';