

DROP TABLE IF EXISTS user_commitments CASCADE;
DROP TABLE IF EXISTS merkle_tree_nodes CASCADE;
DROP TABLE IF EXISTS proof_of_reserve_epochs CASCADE;

-- 1. Table storing Epoch level summary and exchange-wide ZK Schnorr proof
CREATE TABLE proof_of_reserve_epochs (
    epoch_id SERIAL PRIMARY KEY,
    epoch_timestamp TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP,
    claimed_reserve NUMERIC(38, 0) NOT NULL,    -- Total claimed reserve amount S
    merkle_root_hash VARCHAR(64) NOT NULL,      -- Root of the balance commitment tree
    total_commitment_x VARCHAR(64) NOT NULL,    -- C_total.x
    total_commitment_y VARCHAR(64) NOT NULL,    -- C_total.y
    proof_t_x VARCHAR(64) NOT NULL,             -- Schnorr public nonce point T.x
    proof_t_y VARCHAR(64) NOT NULL,             -- Schnorr public nonce point T.y
    proof_z VARCHAR(64) NOT NULL                -- Schnorr scalar response z
);

-- 2. Full Merkle tree levels for inclusion path extraction
CREATE TABLE merkle_tree_nodes (
    epoch_id INT REFERENCES proof_of_reserve_epochs(epoch_id) ON DELETE CASCADE,
    level INT NOT NULL,                         -- 0 = Leaves, 1 = Parent, ..., N = Root
    node_index INT NOT NULL,                    -- Horizontal position in level
    node_hash VARCHAR(64) NOT NULL,
    PRIMARY KEY (epoch_id, level, node_index)
);

-- 3. User commitments (Only hashed UIDs and EC Points on SECP256k1)
CREATE TABLE user_commitments (
    epoch_id INT REFERENCES proof_of_reserve_epochs(epoch_id) ON DELETE CASCADE,
    user_id_hash VARCHAR(64) NOT NULL,          -- SHA-256(user_id)
    leaf_index INT NOT NULL,                    -- Leaf index in tree
    commitment_x VARCHAR(64) NOT NULL,          -- C_i.x
    commitment_y VARCHAR(64) NOT NULL,          -- C_i.y
    PRIMARY KEY (epoch_id, user_id_hash)
);

CREATE INDEX idx_user_lookup ON user_commitments(user_id_hash);
CREATE INDEX idx_tree_lookup ON merkle_tree_nodes(epoch_id, level, node_index);

-- Query to fetch a user's commitment and sibling audit path
-- (Used by the exchange API to serve proof packages to users)
COMMENT ON TABLE user_commitments IS 'Stores zero-knowledge Pedersen commitments for all exchange accounts.';