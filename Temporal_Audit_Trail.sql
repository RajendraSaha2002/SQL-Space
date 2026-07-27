

CREATE SCHEMA IF NOT EXISTS forensics;

-- -------------------------------------------------------------------
-- Current monitored table
-- -------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS forensics.case_record (
    case_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,

    case_title text NOT NULL,
    case_status text NOT NULL
        CHECK (case_status IN ('open', 'investigating', 'closed')),

    owner_name text,
    case_notes text,

    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    updated_at timestamptz NOT NULL DEFAULT clock_timestamp()
);

-- -------------------------------------------------------------------
-- System-versioned row history
-- -------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS forensics.case_record_history (
    history_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,

    case_id bigint NOT NULL,

    row_snapshot jsonb NOT NULL,

    /*
     * [start, end)
     * end = infinity means this was the active version at that time.
     */
    system_period tstzrange NOT NULL,

    recorded_transaction_id bigint NOT NULL,
    recorded_application_name text NOT NULL,
    version_created_at timestamptz NOT NULL,

    CHECK (NOT isempty(system_period))
);

CREATE INDEX IF NOT EXISTS case_record_history_case_id_index
ON forensics.case_record_history(case_id);

CREATE INDEX IF NOT EXISTS case_record_history_period_index
ON forensics.case_record_history
USING gist(system_period);

-- -------------------------------------------------------------------
-- Complete audit log
-- -------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS forensics.audit_log (
    audit_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,

    table_name text NOT NULL,
    operation text NOT NULL
        CHECK (operation IN ('INSERT', 'UPDATE', 'DELETE')),

    record_id bigint NOT NULL,

    before_snapshot jsonb,
    after_snapshot jsonb,

    transaction_id bigint NOT NULL,
    changed_at timestamptz NOT NULL,
    application_name text NOT NULL
);

CREATE INDEX IF NOT EXISTS audit_log_record_id_changed_index
ON forensics.audit_log(record_id, changed_at);

CREATE INDEX IF NOT EXISTS audit_log_transaction_index
ON forensics.audit_log(transaction_id);

-- -------------------------------------------------------------------
-- Trigger function
-- -------------------------------------------------------------------

CREATE OR REPLACE FUNCTION forensics.track_case_record_history()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = forensics, pg_catalog
AS $$
DECLARE
    change_time timestamptz := clock_timestamp();
    transaction_id bigint := txid_current();

    source_application text := COALESCE(
        current_setting('application_name', true),
        'unknown'
    );

    before_data jsonb;
    after_data jsonb;
BEGIN
    IF TG_OP = 'INSERT' THEN
        after_data := to_jsonb(NEW);

        /*
         * Insert the first active system-time version.
         */
        INSERT INTO forensics.case_record_history (
            case_id,
            row_snapshot,
            system_period,
            recorded_transaction_id,
            recorded_application_name,
            version_created_at
        )
        VALUES (
            NEW.case_id,
            after_data,
            tstzrange(change_time, 'infinity', '[)'),
            transaction_id,
            source_application,
            change_time
        );

        INSERT INTO forensics.audit_log (
            table_name,
            operation,
            record_id,
            before_snapshot,
            after_snapshot,
            transaction_id,
            changed_at,
            application_name
        )
        VALUES (
            TG_TABLE_SCHEMA || '.' || TG_TABLE_NAME,
            'INSERT',
            NEW.case_id,
            NULL,
            after_data,
            transaction_id,
            change_time,
            source_application
        );

        RETURN NEW;
    END IF;

    IF TG_OP = 'UPDATE' THEN
        before_data := to_jsonb(OLD);
        after_data := to_jsonb(NEW);

        /*
         * Close the prior system-time version.
         */
        UPDATE forensics.case_record_history
        SET system_period = tstzrange(
            lower(system_period),
            change_time,
            '[)'
        )
        WHERE case_id = OLD.case_id
          AND upper_inf(system_period);

        /*
         * Add a new active system-time version.
         */
        INSERT INTO forensics.case_record_history (
            case_id,
            row_snapshot,
            system_period,
            recorded_transaction_id,
            recorded_application_name,
            version_created_at
        )
        VALUES (
            NEW.case_id,
            after_data,
            tstzrange(change_time, 'infinity', '[)'),
            transaction_id,
            source_application,
            change_time
        );

        INSERT INTO forensics.audit_log (
            table_name,
            operation,
            record_id,
            before_snapshot,
            after_snapshot,
            transaction_id,
            changed_at,
            application_name
        )
        VALUES (
            TG_TABLE_SCHEMA || '.' || TG_TABLE_NAME,
            'UPDATE',
            NEW.case_id,
            before_data,
            after_data,
            transaction_id,
            change_time,
            source_application
        );

        RETURN NEW;
    END IF;

    IF TG_OP = 'DELETE' THEN
        before_data := to_jsonb(OLD);

        /*
         * Close the final system-time version.
         */
        UPDATE forensics.case_record_history
        SET system_period = tstzrange(
            lower(system_period),
            change_time,
            '[)'
        )
        WHERE case_id = OLD.case_id
          AND upper_inf(system_period);

        INSERT INTO forensics.audit_log (
            table_name,
            operation,
            record_id,
            before_snapshot,
            after_snapshot,
            transaction_id,
            changed_at,
            application_name
        )
        VALUES (
            TG_TABLE_SCHEMA || '.' || TG_TABLE_NAME,
            'DELETE',
            OLD.case_id,
            before_data,
            NULL,
            transaction_id,
            change_time,
            source_application
        );

        RETURN OLD;
    END IF;

    RAISE EXCEPTION 'Unsupported trigger operation: %', TG_OP;
END;
$$;

DROP TRIGGER IF EXISTS case_record_audit_trigger
ON forensics.case_record;

CREATE TRIGGER case_record_audit_trigger
AFTER INSERT OR UPDATE OR DELETE
ON forensics.case_record
FOR EACH ROW
EXECUTE FUNCTION forensics.track_case_record_history();

-- -------------------------------------------------------------------
-- Demo data
-- -------------------------------------------------------------------

SET application_name = 'forensics-demo-client';

INSERT INTO forensics.case_record (
    case_title,
    case_status,
    owner_name,
    case_notes
)
VALUES (
    'Suspicious login investigation',
    'open',
    'Alice',
    'Initial case creation'
);

UPDATE forensics.case_record
SET
    case_status = 'investigating',
    owner_name = 'Bob',
    case_notes = 'Assigned to investigator Bob',
    updated_at = clock_timestamp()
WHERE case_id = 1;

UPDATE forensics.case_record
SET
    case_status = 'closed',
    case_notes = 'Investigation completed',
    updated_at = clock_timestamp()
WHERE case_id = 1;

-- -------------------------------------------------------------------
-- Audit-log queries
-- -------------------------------------------------------------------

-- Complete audit trail with before/after snapshots.
SELECT
    audit_id,
    operation,
    record_id,
    transaction_id,
    changed_at,
    application_name,
    before_snapshot,
    after_snapshot
FROM forensics.audit_log
ORDER BY audit_id;

-- -------------------------------------------------------------------
-- Point-in-time temporal queries using tstzrange
-- -------------------------------------------------------------------

/*
 * Replace the timestamp with any required historical point.
 *
 * Example:
 * What did case 1 look like at 3 PM yesterday?
 */
SELECT
    case_id,
    system_period,
    row_snapshot
FROM forensics.case_record_history
WHERE case_id = 1
  AND system_period @> (
      date_trunc('day', clock_timestamp() - interval '1 day')
      + interval '15 hours'
  )
ORDER BY lower(system_period);

-- View every system-time version of a record.
SELECT
    case_id,
    lower(system_period) AS valid_from,
    upper(system_period) AS valid_to,
    row_snapshot,
    recorded_transaction_id,
    recorded_application_name
FROM forensics.case_record_history
WHERE case_id = 1
ORDER BY lower(system_period);

-- -------------------------------------------------------------------
-- Window-function change timeline
-- -------------------------------------------------------------------

/*
 * Shows each version beside its previous version.
 */
WITH version_timeline AS (
    SELECT
        case_id,
        lower(system_period) AS valid_from,
        upper(system_period) AS valid_to,
        row_snapshot,

        lag(row_snapshot) OVER (
            PARTITION BY case_id
            ORDER BY lower(system_period)
        ) AS previous_snapshot,

        lag(lower(system_period)) OVER (
            PARTITION BY case_id
            ORDER BY lower(system_period)
        ) AS previous_version_started_at

    FROM forensics.case_record_history
)
SELECT
    case_id,
    previous_version_started_at,
    valid_from,
    valid_to,
    previous_snapshot,
    row_snapshot AS current_snapshot
FROM version_timeline
WHERE case_id = 1
ORDER BY valid_from;

-- -------------------------------------------------------------------
-- Find the latest state of each record from history
-- -------------------------------------------------------------------

SELECT DISTINCT ON (case_id)
    case_id,
    row_snapshot,
    system_period
FROM forensics.case_record_history
ORDER BY
    case_id,
    lower(system_period) DESC;