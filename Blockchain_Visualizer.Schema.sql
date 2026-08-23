
CREATE TABLE IF NOT EXISTS blockchain_blocks (
    block_index INT PRIMARY KEY,
    previous_hash VARCHAR(64) NOT NULL,
    timestamp_ms BIGINT NOT NULL,
    merkle_root VARCHAR(64) NOT NULL,
    block_hash VARCHAR(64) NOT NULL,
    nonce INT DEFAULT 0
);

-- 3. Transactions Table
CREATE TABLE IF NOT EXISTS block_transactions (
    id SERIAL PRIMARY KEY,
    block_index INT NOT NULL REFERENCES blockchain_blocks(block_index) ON DELETE CASCADE,
    sender VARCHAR(100) NOT NULL,
    recipient VARCHAR(100) NOT NULL,
    amount NUMERIC(16, 4) NOT NULL,
    tx_hash VARCHAR(64) NOT NULL
);

-- ====================================================================
-- SEED DATA (Genesis Block + Initial Blocks)
-- ====================================================================
INSERT INTO blockchain_blocks (block_index, previous_hash, timestamp_ms, merkle_root, block_hash, nonce) VALUES
(0, '0000000000000000000000000000000000000000000000000000000000000000', 1710000000000, '4a5e1e4baab89f3a32518a88c31bc87f618f76673e2cc77ab2127b7afdeda33b', '00008f142e0d37e466d79e51ef3a31c5cf12920f69a19c118165cc1a967fa702', 1042),
(1, '00008f142e0d37e466d79e51ef3a31c5cf12920f69a19c118165cc1a967fa702', 1710000600000, 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855', '00005a3b2cf03b57e937d995cb2e1e07b819f291350a80e19a4e8d356c9a4192', 2089),
(2, '00005a3b2cf03b57e937d995cb2e1e07b819f291350a80e19a4e8d356c9a4192', 1710001200000, 'c5d25603e94a8f60f089600a944a95df93a61c37b8ea03d6d56d0bb412e84ecf', '00003b44b826e792e85a6a6a9b400938f3214b6045952d7e974e4cf19231f421', 3450),
(3, '00003b44b826e792e85a6a6a9b400938f3214b6045952d7e974e4cf19231f421', 1710001800000, '7b6a1251e604084ffad6253457ddf592cb63428d0b2f0a149c95d9095bb12b6f', '000021c7e9095bb12b6fa0f913d8031548e658739a896d8e87498c199583b231', 4912);

INSERT INTO block_transactions (block_index, sender, recipient, amount, tx_hash) VALUES
(0, 'GENESIS_COINBASE', 'Satoshi_Nakamoto', 50.0000, '4a5e1e4baab89f3a32518a88c31bc87f618f76673e2cc77ab2127b7afdeda33b'),
(1, 'Satoshi_Nakamoto', 'Hal_Finney', 10.0000, '9b2c8a142e0d37e466d79e51ef3a31c5cf12920f69a19c118165cc1a967fa702'),
(1, 'Hal_Finney', 'Alice', 2.5000, '1f5e2cf03b57e937d995cb2e1e07b819f291350a80e19a4e8d356c9a41924192'),
(2, 'Alice', 'Bob', 1.2500, '3a44b826e792e85a6a6a9b400938f3214b6045952d7e974e4cf19231f4210093'),
(3, 'Bob', 'Charlie', 0.8500, '6b7a1251e604084ffad6253457ddf592cb63428d0b2f0a149c95d9095bb12b6f');