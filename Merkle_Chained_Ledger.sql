

CREATE EXTENSION IF NOT EXISTS pgcrypto;

CREATE SCHEMA IF NOT EXISTS ledger;

-- -------------------------------------------------------------------
-- Ledger table
-- -------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS ledger.audit_log (
    entry_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,

    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),

    row_data jsonb NOT NULL,

    previous_hash bytea NOT NULL,
    row_hash bytea NOT NULL,

    CONSTRAINT audit_log_hash_length_check
        CHECK (
            octet_length(previous_hash) = 32
            AND octet_length(row_hash) = 32
        )
);

REVOKE ALL ON ledger.audit_log FROM PUBLIC;

-- -------------------------------------------------------------------
-- Hash helpers
-- -------------------------------------------------------------------

CREATE OR REPLACE FUNCTION ledger.zero_hash()
RETURNS bytea
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
AS $$
    SELECT decode(repeat('00', 32), 'hex');
$$;

/*
 * Required hash construction:
 *
 * SHA-256(UTF8(row_data::text) || previous_hash)
 *
 * jsonb::text is canonicalized by PostgreSQL, helping produce stable
 * key ordering for the stored JSON object.
 */
CREATE OR REPLACE FUNCTION ledger.compute_row_hash(
    input_data jsonb,
    input_previous_hash bytea
)
RETURNS bytea
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
AS $$
    SELECT public.digest(
        convert_to(input_data::text, 'UTF8')
        || input_previous_hash,
        'sha256'
    );
$$;

-- -------------------------------------------------------------------
-- Trigger functions
-- -------------------------------------------------------------------

/*
 * Ensures every inserted row has:
 * - Correct previous hash
 * - Correct SHA-256 hash
 *
 * An advisory transaction lock serializes concurrent appends.
 */
CREATE OR REPLACE FUNCTION ledger.validate_insert()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ledger, pg_catalog
AS $$
DECLARE
    expected_previous_hash bytea;
    expected_row_hash bytea;
BEGIN
    PERFORM pg_advisory_xact_lock(
        hashtext('ledger.audit_log.append')
    );

    SELECT row_hash
    INTO expected_previous_hash
    FROM ledger.audit_log
    ORDER BY entry_id DESC
    LIMIT 1;

    expected_previous_hash := COALESCE(
        expected_previous_hash,
        ledger.zero_hash()
    );

    IF NEW.previous_hash <> expected_previous_hash THEN
        RAISE EXCEPTION
            'Invalid previous hash for ledger insert';
    END IF;

    expected_row_hash := ledger.compute_row_hash(
        NEW.row_data,
        NEW.previous_hash
    );

    IF NEW.row_hash <> expected_row_hash THEN
        RAISE EXCEPTION
            'Invalid row hash for ledger insert';
    END IF;

    RETURN NEW;
END;
$$;

/*
 * Blocks all UPDATE and DELETE operations.
 */
CREATE OR REPLACE FUNCTION ledger.block_update_delete()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ledger, pg_catalog
AS $$
BEGIN
    RAISE EXCEPTION
        'Ledger is immutable: % is not permitted',
        TG_OP;
END;
$$;

DROP TRIGGER IF EXISTS audit_log_validate_insert
ON ledger.audit_log;

CREATE TRIGGER audit_log_validate_insert
BEFORE INSERT ON ledger.audit_log
FOR EACH ROW
EXECUTE FUNCTION ledger.validate_insert();

DROP TRIGGER IF EXISTS audit_log_immutable
ON ledger.audit_log;

CREATE TRIGGER audit_log_immutable
BEFORE UPDATE OR DELETE ON ledger.audit_log
FOR EACH ROW
EXECUTE FUNCTION ledger.block_update_delete();

-- -------------------------------------------------------------------
-- Controlled append function
-- -------------------------------------------------------------------

CREATE OR REPLACE FUNCTION ledger.append_entry(
    input_data jsonb
)
RETURNS bigint
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ledger, pg_catalog
AS $$
DECLARE
    previous_entry_hash bytea;
    calculated_hash bytea;
    inserted_entry_id bigint;
BEGIN
    IF input_data IS NULL THEN
        RAISE EXCEPTION 'Ledger row_data cannot be NULL';
    END IF;

    /*
     * Serialize all append operations.
     */
    PERFORM pg_advisory_xact_lock(
        hashtext('ledger.audit_log.append')
    );

    SELECT row_hash
    INTO previous_entry_hash
    FROM ledger.audit_log
    ORDER BY entry_id DESC
    LIMIT 1;

    previous_entry_hash := COALESCE(
        previous_entry_hash,
        ledger.zero_hash()
    );

    calculated_hash := ledger.compute_row_hash(
        input_data,
        previous_entry_hash
    );

    INSERT INTO ledger.audit_log (
        row_data,
        previous_hash,
        row_hash
    )
    VALUES (
        input_data,
        previous_entry_hash,
        calculated_hash
    )
    RETURNING entry_id
    INTO inserted_entry_id;

    RETURN inserted_entry_id;
END;
$$;

REVOKE ALL ON FUNCTION ledger.append_entry(jsonb) FROM PUBLIC;

-- -------------------------------------------------------------------
-- Recursive CTE integrity verifier
-- -------------------------------------------------------------------

CREATE OR REPLACE FUNCTION ledger.verify_chain()
RETURNS TABLE (
    total_entries bigint,
    verified_entries bigint,
    chain_valid boolean,
    first_invalid_entry_id bigint
)
LANGUAGE sql
STABLE
AS $$
    WITH RECURSIVE ordered_entries AS (
        SELECT
            entry_id,
            row_data,
            previous_hash,
            row_hash,
            row_number() OVER (ORDER BY entry_id) AS sequence_number
        FROM ledger.audit_log
    ),

    chain AS (
        /*
         * Genesis row must use the all-zero previous hash.
         */
        SELECT
            entry_id,
            row_data,
            previous_hash,
            row_hash,
            sequence_number,

            (
                previous_hash = ledger.zero_hash()
                AND row_hash = ledger.compute_row_hash(
                    row_data,
                    previous_hash
                )
            ) AS is_valid

        FROM ordered_entries
        WHERE sequence_number = 1

        UNION ALL

        SELECT
            next_entry.entry_id,
            next_entry.row_data,
            next_entry.previous_hash,
            next_entry.row_hash,
            next_entry.sequence_number,

            (
                previous_chain.is_valid
                AND next_entry.previous_hash = previous_chain.row_hash
                AND next_entry.row_hash = ledger.compute_row_hash(
                    next_entry.row_data,
                    next_entry.previous_hash
                )
            ) AS is_valid

        FROM chain AS previous_chain
        JOIN ordered_entries AS next_entry
          ON next_entry.sequence_number
             = previous_chain.sequence_number + 1
    ),

    summary AS (
        SELECT
            (SELECT count(*) FROM ordered_entries) AS total_entries,

            COALESCE(
                (SELECT count(*) FROM chain WHERE is_valid),
                0
            ) AS verified_entries,

            COALESCE(
                bool_and(is_valid),
                true
            ) AS chain_valid,

            min(entry_id) FILTER (
                WHERE NOT is_valid
            ) AS first_invalid_entry_id

        FROM chain
    )

    SELECT
        total_entries,
        verified_entries,
        chain_valid,
        first_invalid_entry_id
    FROM summary;
$$;

-- -------------------------------------------------------------------
-- Demo ledger entries
-- -------------------------------------------------------------------

SELECT ledger.append_entry(
    jsonb_build_object(
        'event', 'USER_LOGIN',
        'username', 'alice',
        'ip', '192.0.2.10'
    )
);

SELECT ledger.append_entry(
    jsonb_build_object(
        'event', 'REPORT_VIEWED',
        'username', 'alice',
        'report_id', 42
    )
);

SELECT ledger.append_entry(
    jsonb_build_object(
        'event', 'USER_LOGOUT',
        'username', 'alice'
    )
);

-- Show the immutable hash chain.
SELECT
    entry_id,
    recorded_at,
    row_data,
    encode(previous_hash, 'hex') AS previous_hash,
    encode(row_hash, 'hex') AS row_hash
FROM ledger.audit_log
ORDER BY entry_id;

-- Full-chain verification in one query.
SELECT *
FROM ledger.verify_chain();

-- -------------------------------------------------------------------
-- Trigger-block demonstration
-- -------------------------------------------------------------------

DO $$
BEGIN
    BEGIN
        UPDATE ledger.audit_log
        SET row_data = jsonb_build_object(
            'event', 'ALTERED_EVENT'
        )
        WHERE entry_id = 2;

    EXCEPTION WHEN OTHERS THEN
        RAISE NOTICE
            'Expected immutable-table block: %',
            SQLERRM;
    END;
END;
$$;

-- Chain remains valid because UPDATE was blocked.
SELECT *
FROM ledger.verify_chain();

-- -------------------------------------------------------------------
-- Superuser tamper demonstration
-- -------------------------------------------------------------------

/*
 * Run the following commands only in a disposable test database
 * as a superuser or table owner. They intentionally bypass triggers.
 *
 * After running them, verify_chain() reports:
 * - chain_valid = false
 * - first_invalid_entry_id = 2
 */

/*
ALTER TABLE ledger.audit_log DISABLE TRIGGER USER;

UPDATE ledger.audit_log
SET row_data = jsonb_build_object(
    'event', 'FORCE_MODIFIED_BY_SUPERUSER',
    'note', 'Integrity verifier should detect this'
)
WHERE entry_id = 2;

ALTER TABLE ledger.audit_log ENABLE TRIGGER USER;

SELECT *
FROM ledger.verify_chain();
*/