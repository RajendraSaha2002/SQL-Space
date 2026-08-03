
-- Step 1: Create Retention Policy & Erasure Audit Log Tables
-- ----------------------------------------------------------------------------
DROP TABLE IF EXISTS erasure_audit_log CASCADE;
DROP TABLE IF EXISTS gdpr_retention_policies CASCADE;

CREATE TABLE gdpr_retention_policies (
    policy_id SERIAL PRIMARY KEY,
    target_schema TEXT NOT NULL DEFAULT 'public',
    target_table TEXT NOT NULL,
    erasure_action TEXT NOT NULL CHECK (erasure_action IN ('HARD_DELETE', 'ANONYMIZE', 'TOMBSTONE')),
    anonymize_expressions JSONB DEFAULT '{}'::jsonb,
    UNIQUE(target_schema, target_table)
);

CREATE TABLE erasure_audit_log (
    audit_id SERIAL PRIMARY KEY,
    erased_at TIMESTAMPTZ DEFAULT clock_timestamp(),
    subject_id INT NOT NULL,
    target_table TEXT NOT NULL,
    target_column TEXT NOT NULL,
    action_applied TEXT NOT NULL,
    rows_affected INT NOT NULL,
    justification TEXT NOT NULL
);

-- ----------------------------------------------------------------------------
-- Step 2: Seed Sample Operational Schema (Users, Orders, Support Tickets, Activity Logs)
-- ----------------------------------------------------------------------------
DROP TABLE IF EXISTS activity_logs CASCADE;
DROP TABLE IF EXISTS support_tickets CASCADE;
DROP TABLE IF EXISTS orders CASCADE;
DROP TABLE IF EXISTS users CASCADE;

CREATE TABLE users (
    user_id INT PRIMARY KEY,
    full_name TEXT NOT NULL,
    email TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT 'ACTIVE'
);

CREATE TABLE orders (
    order_id SERIAL PRIMARY KEY,
    user_id INT REFERENCES users(user_id) ON DELETE CASCADE,
    amount NUMERIC(12,2) NOT NULL,
    customer_notes TEXT
);

CREATE TABLE support_tickets (
    ticket_id SERIAL PRIMARY KEY,
    customer_user_id INT REFERENCES users(user_id),
    issue_description TEXT NOT NULL
);

-- Soft reference table
CREATE TABLE activity_logs (
    log_id SERIAL PRIMARY KEY,
    account_holder_id INT NOT NULL,
    ip_address INET,
    action_name TEXT NOT NULL
);

-- Seed Microdata
INSERT INTO users (user_id, full_name, email) VALUES
(101, 'John Doe', 'john.doe@example.com'),
(102, 'Alice Smith', 'alice@domain.org');

INSERT INTO orders (user_id, amount, customer_notes) VALUES
(101, 250.00, 'Deliver to home address'),
(101, 45.00, 'Leave at door');

INSERT INTO support_tickets (customer_user_id, issue_description) VALUES
(101, 'Forgot password reset link'),
(102, 'Billing question');

INSERT INTO activity_logs (account_holder_id, ip_address, action_name) VALUES
(101, '192.168.1.1', 'LOGIN'),
(101, '192.168.1.1', 'CHECKOUT'),
(102, '10.0.0.1', 'LOGIN');

-- ----------------------------------------------------------------------------
-- Step 3: Seed GDPR Article 17 Retention Policies
-- ----------------------------------------------------------------------------
INSERT INTO gdpr_retention_policies (target_table, erasure_action, anonymize_expressions) VALUES
('users',           'ANONYMIZE', '{"full_name": "''ANONYMIZED USER''", "email": "''deleted_user_101@gdpr.local''", "status": "''FORGOTTEN''"}'::jsonb),
('orders',          'TOMBSTONE', '{"customer_notes": "''[REDACTED PURSUANT TO GDPR ARTICLE 17]''"}'::jsonb),
('support_tickets', 'HARD_DELETE', '{}'::jsonb),
('activity_logs',   'HARD_DELETE', '{}'::jsonb);

-- ----------------------------------------------------------------------------
-- Step 4: Core Article 17 Right-to-Erasure Cascade Engine
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION execute_gdpr_article17_erasure(
    p_subject_id INT,
    p_schema_name TEXT DEFAULT 'public'
)
RETURNS TABLE(
    table_name TEXT,
    column_name TEXT,
    action_taken TEXT,
    affected_rows INT
) AS $$
DECLARE
    ref_rec RECORD;
    v_action TEXT;
    v_exprs JSONB;
    v_sql TEXT;
    v_count INT;
    v_set_clause TEXT;
    key_col TEXT;
    val_expr TEXT;
BEGIN
    -- Temporary table to hold matching integer columns
    CREATE TEMP TABLE IF NOT EXISTS temp_related_columns (
        rel_table TEXT,
        rel_column TEXT
    ) ON COMMIT DROP;
    
    DELETE FROM temp_related_columns;

    -- A. Traversal 1: Explicit Foreign Keys via information_schema (Filtered by INTEGER data types)
    INSERT INTO temp_related_columns (rel_table, rel_column)
    SELECT 
        kcu.table_name,
        kcu.column_name
    FROM information_schema.table_constraints tc
    JOIN information_schema.key_column_usage kcu 
      ON tc.constraint_name = kcu.constraint_name 
     AND tc.table_schema = kcu.table_schema
    JOIN information_schema.constraint_column_usage ccu 
      ON ccu.constraint_name = tc.constraint_name 
     AND ccu.table_schema = tc.table_schema
    JOIN information_schema.columns c
      ON c.table_schema = kcu.table_schema
     AND c.table_name = kcu.table_name
     AND c.column_name = kcu.column_name
    WHERE tc.constraint_type = 'FOREIGN KEY'
      AND ccu.table_name = 'users'
      AND ccu.column_name = 'user_id'
      AND kcu.table_schema = p_schema_name
      AND c.data_type IN ('integer', 'bigint', 'smallint');

    -- B. Traversal 2: Soft References (Integer type matching '_id')
    INSERT INTO temp_related_columns (rel_table, rel_column)
    SELECT 
        c.table_name, 
        c.column_name
    FROM information_schema.columns c
    WHERE c.table_schema = p_schema_name
      AND c.table_name IN ('orders', 'support_tickets', 'activity_logs')
      AND c.data_type IN ('integer', 'bigint', 'smallint')
      AND (c.column_name ~* '(user_id|customer_user_id|account_holder_id|subject_id)')
      AND (c.table_name, c.column_name) NOT IN (SELECT rel_table, rel_column FROM temp_related_columns);

    -- C. Include Primary Subject Table
    INSERT INTO temp_related_columns (rel_table, rel_column) VALUES ('users', 'user_id');

    -- Iterate through discovered related tables
    FOR ref_rec IN SELECT DISTINCT rel_table, rel_column FROM temp_related_columns LOOP
        v_count := 0;

        -- Fetch Retention Policy rule for target table
        SELECT erasure_action, anonymize_expressions 
        INTO v_action, v_exprs
        FROM gdpr_retention_policies
        WHERE target_schema = p_schema_name AND target_table = ref_rec.rel_table;

        IF v_action IS NULL THEN
            v_action := 'HARD_DELETE';
        END IF;

        -- 1. HARD DELETE Action
        IF v_action = 'HARD_DELETE' THEN
            v_sql := FORMAT('DELETE FROM %I.%I WHERE %I = %s', p_schema_name, ref_rec.rel_table, ref_rec.rel_column, p_subject_id);
            EXECUTE v_sql;
            GET DIAGNOSTICS v_count = ROW_COUNT;

        -- 2. ANONYMIZE Action
        ELSIF v_action = 'ANONYMIZE' THEN
            v_set_clause := '';
            FOR key_col, val_expr IN SELECT * FROM jsonb_each_text(v_exprs) LOOP
                v_set_clause := v_set_clause || FORMAT('%I = %s, ', key_col, val_expr);
            END LOOP;
            v_set_clause := rtrim(v_set_clause, ', ');

            IF v_set_clause <> '' THEN
                v_sql := FORMAT('UPDATE %I.%I SET %s WHERE %I = %s', p_schema_name, ref_rec.rel_table, v_set_clause, ref_rec.rel_column, p_subject_id);
                EXECUTE v_sql;
                GET DIAGNOSTICS v_count = ROW_COUNT;
            END IF;

        -- 3. TOMBSTONE Action
        ELSIF v_action = 'TOMBSTONE' THEN
            v_set_clause := '';
            FOR key_col, val_expr IN SELECT * FROM jsonb_each_text(v_exprs) LOOP
                v_set_clause := v_set_clause || FORMAT('%I = %s, ', key_col, val_expr);
            END LOOP;
            v_set_clause := rtrim(v_set_clause, ', ');

            IF v_set_clause <> '' THEN
                v_sql := FORMAT('UPDATE %I.%I SET %s WHERE %I = %s', p_schema_name, ref_rec.rel_table, v_set_clause, ref_rec.rel_column, p_subject_id);
                EXECUTE v_sql;
                GET DIAGNOSTICS v_count = ROW_COUNT;
            END IF;
        END IF;

        -- Record Audit Log entry
        IF v_count > 0 THEN
            INSERT INTO erasure_audit_log (subject_id, target_table, target_column, action_applied, rows_affected, justification)
            VALUES (
                p_subject_id, 
                ref_rec.rel_table, 
                ref_rec.rel_column, 
                v_action, 
                v_count, 
                'GDPR Article 17 Right-to-be-Forgotten Request Processed'
            );

            table_name := ref_rec.rel_table;
            column_name := ref_rec.rel_column;
            action_taken := v_action;
            affected_rows := v_count;
            RETURN NEXT;
        END IF;

    END LOOP;
END;
$$ LANGUAGE plpgsql;

-- ----------------------------------------------------------------------------
-- Step 5: Execute Article 17 Erasure for Subject ID 101 ('John Doe')
-- ----------------------------------------------------------------------------

-- Run GDPR Erasure Cascade Engine
SELECT * FROM execute_gdpr_article17_erasure(p_subject_id => 101);

-- ----------------------------------------------------------------------------
-- Step 6: Post-Erasure Inspection & Audit Logs
-- ----------------------------------------------------------------------------

-- 1. Verify User 101 Record Anonymized
SELECT '=== USERS TABLE POST-ERASURE ===' AS report;
SELECT * FROM users;

-- 2. Verify Orders Table Tombstoned
SELECT '=== ORDERS TABLE POST-ERASURE ===' AS report;
SELECT * FROM orders;

-- 3. Verify Activity Logs Deleted
SELECT '=== ACTIVITY LOGS POST-ERASURE ===' AS report;
SELECT * FROM activity_logs;

-- 4. View Official Audit Trail
SELECT '=== GDPR ARTICLE 17 AUDIT TRAIL ===' AS report;
SELECT audit_id, erased_at, subject_id, target_table, target_column, action_applied, rows_affected, justification 
FROM erasure_audit_log;