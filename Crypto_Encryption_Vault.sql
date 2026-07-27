

CREATE EXTENSION IF NOT EXISTS pgcrypto;

CREATE SCHEMA IF NOT EXISTS vault;

-- -------------------------------------------------------------------
-- Roles
-- -------------------------------------------------------------------

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_roles WHERE rolname = 'vault_authorized'
    ) THEN
        CREATE ROLE vault_authorized NOLOGIN;
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_roles WHERE rolname = 'vault_writer'
    ) THEN
        CREATE ROLE vault_writer NOLOGIN;
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_roles WHERE rolname = 'vault_rotator'
    ) THEN
        CREATE ROLE vault_rotator NOLOGIN;
    END IF;
END;
$$;

-- Demo-only: grant the migration user the required roles.
-- In production, grant these roles only to intended application roles.
DO $$
BEGIN
    EXECUTE format('GRANT vault_authorized TO %I', session_user);
    EXECUTE format('GRANT vault_writer TO %I', session_user);
    EXECUTE format('GRANT vault_rotator TO %I', session_user);
END;
$$;

GRANT USAGE ON SCHEMA vault
TO vault_authorized, vault_writer, vault_rotator;

-- -------------------------------------------------------------------
-- Tables
-- -------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS vault.encryption_keys (
    key_id uuid PRIMARY KEY DEFAULT public.gen_random_uuid(),
    wrapped_data_key bytea NOT NULL,
    status text NOT NULL
        CHECK (status IN ('active', 'retired')),
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    retired_at timestamptz
);

CREATE UNIQUE INDEX IF NOT EXISTS one_active_vault_key
ON vault.encryption_keys (status)
WHERE status = 'active';

CREATE TABLE IF NOT EXISTS vault.customer_vault (
    customer_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    full_name text NOT NULL,

    key_id uuid NOT NULL
        REFERENCES vault.encryption_keys(key_id),

    ssn_ciphertext bytea,
    credit_card_ciphertext bytea,
    notes_ciphertext bytea,

    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    updated_at timestamptz NOT NULL DEFAULT clock_timestamp()
);

CREATE INDEX IF NOT EXISTS customer_vault_key_id_index
ON vault.customer_vault(key_id);

REVOKE ALL ON vault.encryption_keys FROM PUBLIC;
REVOKE ALL ON vault.customer_vault FROM PUBLIC;

-- -------------------------------------------------------------------
-- Master-key and role helpers
-- -------------------------------------------------------------------

/*
 * The master key must be supplied by the trusted application connection:
 *
 * SELECT set_config('vault.master_key', 'secret-from-KMS', false);
 *
 * false means session-local, not transaction-local.
 */
CREATE OR REPLACE FUNCTION vault.master_key()
RETURNS text
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = vault, pg_catalog
AS $$
DECLARE
    key_value text;
BEGIN
    key_value := current_setting('vault.master_key', true);

    IF key_value IS NULL OR key_value = '' THEN
        RAISE EXCEPTION
            'vault.master_key is not set for this database session';
    END IF;

    RETURN key_value;
END;
$$;

CREATE OR REPLACE FUNCTION vault.require_role(required_role name)
RETURNS void
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = vault, pg_catalog
AS $$
BEGIN
    IF NOT pg_has_role(session_user, required_role, 'member') THEN
        RAISE EXCEPTION
            'Role % is required for this vault operation',
            required_role;
    END IF;
END;
$$;

-- -------------------------------------------------------------------
-- Envelope encryption functions
-- -------------------------------------------------------------------

/*
 * Creates a random 256-bit data key, then encrypts/wraps it with the
 * session master key. The plaintext data key is never stored in a table.
 */
CREATE OR REPLACE FUNCTION vault.register_data_key()
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = vault, pg_catalog
AS $$
DECLARE
    new_key_id uuid;
    random_data_key bytea;
BEGIN
    PERFORM vault.require_role('vault_rotator');

    random_data_key := public.gen_random_bytes(32);

    INSERT INTO vault.encryption_keys (
        wrapped_data_key,
        status
    )
    VALUES (
        public.pgp_sym_encrypt_bytea(
            random_data_key,
            vault.master_key(),
            'cipher-algo=aes256, compress-algo=0'
        ),
        'active'
    )
    RETURNING key_id INTO new_key_id;

    RETURN new_key_id;
END;
$$;

/*
 * Decrypts an envelope-wrapped data key and returns a hexadecimal password.
 * This function is intentionally not granted to ordinary application roles.
 */
CREATE OR REPLACE FUNCTION vault.data_key_password(input_key_id uuid)
RETURNS text
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = vault, pg_catalog
AS $$
DECLARE
    wrapped_key bytea;
    raw_data_key bytea;
BEGIN
    SELECT wrapped_data_key
    INTO wrapped_key
    FROM vault.encryption_keys
    WHERE key_id = input_key_id;

    IF wrapped_key IS NULL THEN
        RAISE EXCEPTION 'Unknown encryption key: %', input_key_id;
    END IF;

    raw_data_key := public.pgp_sym_decrypt_bytea(
        wrapped_key,
        vault.master_key()
    );

    RETURN encode(raw_data_key, 'hex');
END;
$$;

CREATE OR REPLACE FUNCTION vault.encrypt_text_with_key(
    plain_text text,
    input_key_id uuid
)
RETURNS bytea
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = vault, pg_catalog
AS $$
    SELECT CASE
        WHEN plain_text IS NULL THEN NULL
        ELSE public.pgp_sym_encrypt(
            plain_text,
            vault.data_key_password(input_key_id),
            'cipher-algo=aes256, compress-algo=0'
        )
    END;
$$;

CREATE OR REPLACE FUNCTION vault.decrypt_text_with_key(
    encrypted_value bytea,
    input_key_id uuid
)
RETURNS text
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = vault, pg_catalog
AS $$
    SELECT CASE
        WHEN encrypted_value IS NULL THEN NULL
        ELSE public.pgp_sym_decrypt(
            encrypted_value,
            vault.data_key_password(input_key_id)
        )
    END;
$$;

CREATE OR REPLACE FUNCTION vault.active_key_id()
RETURNS uuid
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = vault, pg_catalog
AS $$
DECLARE
    active_id uuid;
BEGIN
    SELECT key_id
    INTO active_id
    FROM vault.encryption_keys
    WHERE status = 'active';

    IF active_id IS NULL THEN
        RAISE EXCEPTION 'No active vault data key exists';
    END IF;

    RETURN active_id;
END;
$$;

-- -------------------------------------------------------------------
-- Insert and rotation procedures
-- -------------------------------------------------------------------

CREATE OR REPLACE FUNCTION vault.insert_customer(
    input_full_name text,
    input_ssn text,
    input_credit_card text,
    input_notes text
)
RETURNS bigint
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = vault, pg_catalog
AS $$
DECLARE
    active_id uuid;
    inserted_customer_id bigint;
BEGIN
    PERFORM vault.require_role('vault_writer');

    active_id := vault.active_key_id();

    INSERT INTO vault.customer_vault (
        full_name,
        key_id,
        ssn_ciphertext,
        credit_card_ciphertext,
        notes_ciphertext
    )
    VALUES (
        input_full_name,
        active_id,
        vault.encrypt_text_with_key(input_ssn, active_id),
        vault.encrypt_text_with_key(input_credit_card, active_id),
        vault.encrypt_text_with_key(input_notes, active_id)
    )
    RETURNING customer_id INTO inserted_customer_id;

    RETURN inserted_customer_id;
END;
$$;

/*
 * Creates a new data key and re-encrypts every sensitive column.
 */
CREATE OR REPLACE FUNCTION vault.rotate_data_key()
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = vault, pg_catalog
AS $$
DECLARE
    old_key_id uuid;
    new_key_id uuid;
BEGIN
    PERFORM vault.require_role('vault_rotator');

    old_key_id := vault.active_key_id();
    new_key_id := vault.register_data_key();

    UPDATE vault.customer_vault
    SET
        ssn_ciphertext = CASE
            WHEN ssn_ciphertext IS NULL THEN NULL
            ELSE vault.encrypt_text_with_key(
                vault.decrypt_text_with_key(ssn_ciphertext, key_id),
                new_key_id
            )
        END,

        credit_card_ciphertext = CASE
            WHEN credit_card_ciphertext IS NULL THEN NULL
            ELSE vault.encrypt_text_with_key(
                vault.decrypt_text_with_key(credit_card_ciphertext, key_id),
                new_key_id
            )
        END,

        notes_ciphertext = CASE
            WHEN notes_ciphertext IS NULL THEN NULL
            ELSE vault.encrypt_text_with_key(
                vault.decrypt_text_with_key(notes_ciphertext, key_id),
                new_key_id
            )
        END,

        key_id = new_key_id,
        updated_at = clock_timestamp();

    UPDATE vault.encryption_keys
    SET
        status = 'retired',
        retired_at = clock_timestamp()
    WHERE key_id = old_key_id;

    RETURN new_key_id;
END;
$$;

-- -------------------------------------------------------------------
-- Authorized transparent decryption view
-- -------------------------------------------------------------------

CREATE OR REPLACE VIEW vault.authorized_customer_view
WITH (security_barrier = true)
AS
SELECT
    customer_id,
    full_name,
    vault.decrypt_text_with_key(ssn_ciphertext, key_id) AS ssn,
    vault.decrypt_text_with_key(
        credit_card_ciphertext,
        key_id
    ) AS credit_card,
    vault.decrypt_text_with_key(notes_ciphertext, key_id) AS notes,
    created_at,
    updated_at
FROM vault.customer_vault;

REVOKE ALL ON vault.authorized_customer_view FROM PUBLIC;
GRANT SELECT ON vault.authorized_customer_view TO vault_authorized;

-- Only writers can add encrypted rows through the function.
REVOKE ALL ON FUNCTION vault.insert_customer(text, text, text, text)
FROM PUBLIC;

GRANT EXECUTE ON FUNCTION vault.insert_customer(text, text, text, text)
TO vault_writer;

-- Only rotation administrators can rotate keys.
REVOKE ALL ON FUNCTION vault.rotate_data_key() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION vault.rotate_data_key() TO vault_rotator;

-- Do not grant decrypt/key-unwrapping helpers to normal users.
REVOKE ALL ON FUNCTION vault.master_key() FROM PUBLIC;
REVOKE ALL ON FUNCTION vault.data_key_password(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION vault.encrypt_text_with_key(text, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION vault.decrypt_text_with_key(bytea, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION vault.active_key_id() FROM PUBLIC;

-- -------------------------------------------------------------------
-- Demo setup
-- -------------------------------------------------------------------

/*
 * DEMO ONLY.
 * Replace with a master key supplied by your application/KMS.
 */
SELECT set_config(
    'vault.master_key',
    'demo-master-key-do-not-use-in-production',
    false
);

-- Create the initial active data key if it does not exist.
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM vault.encryption_keys
        WHERE status = 'active'
    ) THEN
        PERFORM vault.register_data_key();
    END IF;
END;
$$;

-- Seed data only once.
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM vault.customer_vault
        WHERE full_name = 'Ada Lovelace'
    ) THEN
        PERFORM vault.insert_customer(
            'Ada Lovelace',
            '123-45-6789',
            '4111-1111-1111-1111',
            'Demo customer record containing sensitive notes.'
        );
    END IF;
END;
$$;

-- -------------------------------------------------------------------
-- Demo queries
-- -------------------------------------------------------------------

-- Base table contains ciphertext only.
SELECT
    customer_id,
    full_name,
    key_id,
    encode(ssn_ciphertext, 'hex') AS encrypted_ssn,
    encode(credit_card_ciphertext, 'hex') AS encrypted_credit_card
FROM vault.customer_vault;

-- Authorized role receives transparently decrypted values.
SELECT *
FROM vault.authorized_customer_view;

-- View active and retired envelope-wrapped data keys.
SELECT
    key_id,
    status,
    created_at,
    retired_at,
    encode(wrapped_data_key, 'hex') AS wrapped_data_key
FROM vault.encryption_keys
ORDER BY created_at;

-- Optional key-rotation demonstration:
-- SELECT vault.rotate_data_key();
-- SELECT * FROM vault.authorized_customer_view;