
-- Step 1: Create GDPR Data Map Inventory Table
-- ----------------------------------------------------------------------------
DROP TABLE IF EXISTS gdpr_pii_data_map CASCADE;

CREATE TABLE gdpr_pii_data_map (
    map_id SERIAL PRIMARY KEY,
    scanned_at TIMESTAMPTZ DEFAULT clock_timestamp(),
    schema_name TEXT NOT NULL,
    table_name TEXT NOT NULL,
    column_name TEXT NOT NULL,
    data_type TEXT NOT NULL,
    detected_pii_type TEXT NOT NULL,
    classification_level TEXT NOT NULL CHECK (classification_level IN ('Public', 'Internal', 'Confidential', 'Restricted')),
    detection_method TEXT NOT NULL, -- 'Column Name Match', 'Content Regex Sample', 'Luhn Check'
    sample_match_count INT DEFAULT 0
);

-- ----------------------------------------------------------------------------
-- Step 2: Helper Function - Luhn Algorithm for Credit Card Validation
-- Validates if a string is a mathematically valid Payment Card PAN
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION is_luhn_valid(p_card_no TEXT) 
RETURNS BOOLEAN AS $$
DECLARE
    v_clean_no TEXT;
    v_len INT;
    v_sum INT := 0;
    v_digit INT;
    v_parity INT;
    i INT;
BEGIN
    -- Strip non-digit characters
    v_clean_no := regexp_replace(p_card_no, '\D', '', 'g');
    v_len := length(v_clean_no);

    -- Credit card length sanity check (13 to 19 digits)
    IF v_len < 13 OR v_len > 19 THEN
        RETURN FALSE;
    END IF;

    v_parity := v_len % 2;

    FOR i IN 1..v_len LOOP
        v_digit := substring(v_clean_no FROM i FOR 1)::INT;
        IF i % 2 = v_parity THEN
            v_digit := v_digit * 2;
            IF v_digit > 9 THEN
                v_digit := v_digit - 9;
            END IF;
        END IF;
        v_sum := v_sum + v_digit;
    END LOOP;

    RETURN (v_sum % 10 = 0);
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- ----------------------------------------------------------------------------
-- Step 3: Core PII Discovery Scanner Function
-- Scans database metadata + samples column contents for regex/Luhn matches
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION run_pii_discovery_scanner(p_schema_name TEXT DEFAULT 'public')
RETURNS INT AS $$
DECLARE
    col RECORD;
    v_sample_query TEXT;
    v_sample_rows TEXT[];
    v_row_val TEXT;
    
    -- Detection tracking
    v_pii_type TEXT;
    v_classification TEXT;
    v_detection_method TEXT;
    v_match_count INT;
    v_inserted_records INT := 0;
BEGIN
    -- Clear previous scan results for the schema
    DELETE FROM gdpr_pii_data_map WHERE schema_name = p_schema_name;

    -- Iterate through columns in information_schema
    FOR col IN 
        SELECT table_schema, table_name, column_name, data_type
        FROM information_schema.columns
        WHERE table_schema = p_schema_name
          AND table_name NOT IN ('gdpr_pii_data_map')
          AND data_type IN ('text', 'character varying', 'varchar', 'character', 'numeric', 'bigint', 'integer', 'date')
    LOOP
        v_pii_type := NULL;
        v_classification := NULL;
        v_detection_method := NULL;
        v_match_count := 0;

        -- --------------------------------------------------------------------
        -- PHASE 1: Metadata Name Matching
        -- --------------------------------------------------------------------
        IF col.column_name ~* '(ssn|social_security|national_id)' THEN
            v_pii_type := 'Social Security Number (SSN)';
            v_classification := 'Restricted';
            v_detection_method := 'Column Name Match';
        ELSIF col.column_name ~* '(card|pan|credit_card|cvv|iban|account_num)' THEN
            v_pii_type := 'Financial Data / PAN';
            v_classification := 'Restricted';
            v_detection_method := 'Column Name Match';
        ELSIF col.column_name ~* '(email|mail_addr)' THEN
            v_pii_type := 'Email Address';
            v_classification := 'Confidential';
            v_detection_method := 'Column Name Match';
        ELSIF col.column_name ~* '(phone|mobile|telephone|cell)' THEN
            v_pii_type := 'Phone Number';
            v_classification := 'Confidential';
            v_detection_method := 'Column Name Match';
        ELSIF col.column_name ~* '(dob|birth|date_of_birth)' THEN
            v_pii_type := 'Date of Birth';
            v_classification := 'Confidential';
            v_detection_method := 'Column Name Match';
        END IF;

        -- --------------------------------------------------------------------
        -- PHASE 2: Content Sampling & Regex Pattern Matching
        -- --------------------------------------------------------------------
        IF v_pii_type IS NULL AND col.data_type IN ('text', 'character varying', 'varchar') THEN
            BEGIN
                -- Sample up to 100 non-null rows safely using dynamic SQL
                v_sample_query := FORMAT(
                    'SELECT ARRAY(SELECT %I::text FROM %I.%I WHERE %I IS NOT NULL LIMIT 100)',
                    col.column_name, col.table_schema, col.table_name, col.column_name
                );
                EXECUTE v_sample_query INTO v_sample_rows;

                IF v_sample_rows IS NOT NULL AND array_length(v_sample_rows, 1) > 0 THEN
                    FOREACH v_row_val IN ARRAY v_sample_rows LOOP
                        -- 1. Check Email Pattern Regex
                        IF v_row_val ~* '^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$' THEN
                            v_match_count := v_match_count + 1;
                            v_pii_type := 'Email Address';
                            v_classification := 'Confidential';
                            v_detection_method := 'Content Regex Sample';

                        -- 2. Check IBAN Pattern Regex
                        ELSIF v_row_val ~* '^[A-Z]{2}[0-9]{2}[A-Z0-9]{11,30}$' THEN
                            v_match_count := v_match_count + 1;
                            v_pii_type := 'IBAN Bank Account';
                            v_classification := 'Restricted';
                            v_detection_method := 'Content Regex Sample';

                        -- 3. Check Credit Card PAN via Luhn Algorithm
                        ELSIF is_luhn_valid(v_row_val) THEN
                            v_match_count := v_match_count + 1;
                            v_pii_type := 'Credit Card Number (PAN)';
                            v_classification := 'Restricted';
                            v_detection_method := 'Luhn Check';
                        END IF;
                    END LOOP;
                END IF;
            EXCEPTION WHEN OTHERS THEN
                -- Gracefully handle inaccessible or locked tables
                NULL;
            END;
        END IF;

        -- Default classification for non-PII internal columns
        IF v_pii_type IS NULL THEN
            v_pii_type := 'Non-PII Standard Data';
            v_classification := 'Internal';
            v_detection_method := 'Metadata Inspection';
        END IF;

        -- Record discovery in the GDPR Data Map
        INSERT INTO gdpr_pii_data_map (
            schema_name, table_name, column_name, data_type, 
            detected_pii_type, classification_level, detection_method, sample_match_count
        ) VALUES (
            col.table_schema, col.table_name, col.column_name, col.data_type, 
            v_pii_type, v_classification, v_detection_method, v_match_count
        );

        v_inserted_records := v_inserted_records + 1;
    END LOOP;

    RETURN v_inserted_records;
END;
$$ LANGUAGE plpgsql;

-- ----------------------------------------------------------------------------
-- Step 4: Seed Sample Target Tables to Test the Scanner
-- ----------------------------------------------------------------------------
DROP TABLE IF EXISTS customer_orders CASCADE;
DROP TABLE IF EXISTS user_accounts CASCADE;

-- Table A: Metadata Matches
CREATE TABLE user_accounts (
    user_id SERIAL PRIMARY KEY,
    username TEXT,
    email_address TEXT,           -- Column name match
    phone_number TEXT,            -- Column name match
    ssn_code TEXT                 -- Column name match
);

-- Table B: Obfuscated Column Names (Content Regex & Luhn matches)
CREATE TABLE customer_orders (
    order_id SERIAL PRIMARY KEY,
    generic_col_a TEXT,           -- Contains emails
    generic_col_b TEXT,           -- Contains Luhn-valid credit card numbers
    generic_col_c TEXT            -- Contains IBAN numbers
);

-- Seed Table A
INSERT INTO user_accounts (username, email_address, phone_number, ssn_code) VALUES
('john_doe', 'john@example.com', '+1-555-019-2831', '999-00-1234');

-- Seed Table B with Obfuscated PII
INSERT INTO customer_orders (generic_col_a, generic_col_b, generic_col_c) VALUES
('alice.smith@domain.org', '4532718293811234', 'GB82WEST12345698765432'),
('bob.worker@corp.net',    '5412883411005678', 'DE89370400440532013000');

-- ----------------------------------------------------------------------------
-- Step 5: Execute Scanner & Display GDPR Data Map Report
-- ----------------------------------------------------------------------------
-- Run Scanner
SELECT run_pii_discovery_scanner('public') AS total_columns_scanned;

-- Display GDPR Classification Data Map Report
SELECT 
    schema_name,
    table_name,
    column_name,
    data_type,
    detected_pii_type,
    classification_level,
    detection_method,
    sample_match_count
FROM gdpr_pii_data_map
ORDER BY 
    CASE classification_level 
        WHEN 'Restricted' THEN 1 
        WHEN 'Confidential' THEN 2 
        WHEN 'Internal' THEN 3 
        ELSE 4 
    END, 
    table_name, 
    column_name;