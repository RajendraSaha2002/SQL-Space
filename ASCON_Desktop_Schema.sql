

DROP VIEW IF EXISTS view_vault_audit_trail;
DROP TABLE IF EXISTS vault_audit_log CASCADE;

CREATE TABLE vault_audit_log (
    audit_id SERIAL PRIMARY KEY,
    filename_hash VARCHAR(64) NOT NULL,        -- SHA-256 hash of original file path
    original_filename VARCHAR(255) NOT NULL,
    file_size_bytes BIGINT NOT NULL,
    operation_type VARCHAR(16) NOT NULL,       -- 'ENCRYPT' or 'DECRYPT'
    ascon_nonce_hex VARCHAR(32) NOT NULL,      -- 128-bit Nonce
    ascon_tag_hex VARCHAR(32) NOT NULL,        -- 128-bit Authentication Tag
    auth_status VARCHAR(16) NOT NULL,          -- 'AUTHENTICATED', 'FAILED'
    logged_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP
);

CREATE INDEX idx_audit_filehash ON vault_audit_log(filename_hash);
CREATE INDEX idx_audit_timestamp ON vault_audit_log(logged_at);

-- Audit query view
CREATE OR REPLACE VIEW view_vault_audit_trail AS
SELECT 
    audit_id,
    original_filename,
    operation_type,
    file_size_bytes,
    ascon_tag_hex,
    auth_status,
    logged_at
FROM vault_audit_log
ORDER BY logged_at DESC;