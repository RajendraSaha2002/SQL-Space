
-- Step 1: Create Privileged and Standard Roles
-- ----------------------------------------------------------------------------
DO $$ 
BEGIN
    -- Role authorized to view unmasked PII/PAN data
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'data_officer') THEN
        CREATE ROLE data_officer WITH LOGIN PASSWORD 'officer_pass';
    END IF;

    -- Standard application role with restricted view rights (sees masked data)
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'support_agent') THEN
        CREATE ROLE support_agent WITH LOGIN PASSWORD 'agent_pass';
    END IF;
END $$;

-- ----------------------------------------------------------------------------
-- Step 2: Clean Up & Create Underlying Customer Data Table
-- ----------------------------------------------------------------------------
DROP VIEW IF EXISTS v_customer_masked CASCADE;
DROP TABLE IF EXISTS customer_pii CASCADE;

CREATE TABLE customer_pii (
    customer_id SERIAL PRIMARY KEY,
    full_name TEXT NOT NULL,
    email TEXT NOT NULL,
    phone_number TEXT NOT NULL,
    credit_card_pan TEXT NOT NULL,
    ssn TEXT NOT NULL
);

-- Insert sample records
INSERT INTO customer_pii (full_name, email, phone_number, credit_card_pan, ssn) VALUES
    ('John Doe', 'johndoe@example.com', '+1-555-019-2831', '4532-7182-9381-1234', '999-00-1234'),
    ('Alice Smith', 'alice.smith@domain.org', '+44-20-7946-0912', '5412-8834-1100-5678', '999-00-5678'),
    ('Robert Johnson', 'robert.j@corp.net', '+1-800-555-0143', '3782-8224-6310-9012', '999-00-9012');

-- ----------------------------------------------------------------------------
-- Step 3: Create Reusable Masking Helper Functions (PII, PAN, Phone, SSN)
-- ----------------------------------------------------------------------------

-- Function A: Email Masking (e.g., "j***@example.com")
CREATE OR REPLACE FUNCTION mask_email(p_email TEXT) 
RETURNS TEXT AS $$
BEGIN
    IF p_email IS NULL OR POSITION('@' IN p_email) = 0 THEN
        RETURN '***';
    END IF;
    RETURN SUBSTRING(p_email FROM 1 FOR 1) || '***@' || SUBSTRING(p_email FROM POSITION('@' IN p_email) + 1);
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- Function B: Credit Card / PAN Masking (e.g., "****-****-****-1234")
CREATE OR REPLACE FUNCTION mask_pan(p_pan TEXT) 
RETURNS TEXT AS $$
BEGIN
    IF p_pan IS NULL OR LENGTH(p_pan) < 4 THEN
        RETURN '****-****-****-****';
    END IF;
    RETURN '****-****-****-' || RIGHT(p_pan, 4);
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- Function C: Phone Number Masking (e.g., "+1-***-***-2831")
CREATE OR REPLACE FUNCTION mask_phone(p_phone TEXT) 
RETURNS TEXT AS $$
BEGIN
    IF p_phone IS NULL OR LENGTH(p_phone) < 4 THEN
        RETURN '***-***-****';
    END IF;
    RETURN LEFT(p_phone, 3) || '-***-***-' || RIGHT(p_phone, 4);
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- Function D: SSN Masking (e.g., "***-**-1234")
CREATE OR REPLACE FUNCTION mask_ssn(p_ssn TEXT) 
RETURNS TEXT AS $$
BEGIN
    IF p_ssn IS NULL OR LENGTH(p_ssn) < 4 THEN
        RETURN '***-**-****';
    END IF;
    RETURN '***-**-' || RIGHT(p_ssn, 4);
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- ----------------------------------------------------------------------------
-- Step 4: Create Dynamic Data Masking View
-- Evaluates user privileges dynamically via pg_has_role() at query time
-- ----------------------------------------------------------------------------
CREATE OR REPLACE VIEW v_customer_masked AS
SELECT 
    customer_id,
    
    -- Full Name Masking Logic
    CASE 
        WHEN pg_has_role(CURRENT_USER, 'data_officer', 'MEMBER') THEN full_name
        ELSE SUBSTRING(full_name FROM 1 FOR 1) || '. *****'
    END AS full_name,

    -- Email Masking Logic
    CASE 
        WHEN pg_has_role(CURRENT_USER, 'data_officer', 'MEMBER') THEN email
        ELSE mask_email(email)
    END AS email,

    -- Phone Masking Logic
    CASE 
        WHEN pg_has_role(CURRENT_USER, 'data_officer', 'MEMBER') THEN phone_number
        ELSE mask_phone(phone_number)
    END AS phone_number,

    -- PAN Masking Logic
    CASE 
        WHEN pg_has_role(CURRENT_USER, 'data_officer', 'MEMBER') THEN credit_card_pan
        ELSE mask_pan(credit_card_pan)
    END AS credit_card_pan,

    -- SSN Masking Logic
    CASE 
        WHEN pg_has_role(CURRENT_USER, 'data_officer', 'MEMBER') THEN ssn
        ELSE mask_ssn(ssn)
    END AS ssn

FROM customer_pii;

-- ----------------------------------------------------------------------------
-- Step 5: Configure Permissions & Security Barrier
-- ----------------------------------------------------------------------------
-- Ensure view uses security barrier to prevent side-channel leakage
ALTER VIEW v_customer_masked SET (security_barrier = true);

-- Grant privileges to view (Deny access to base table for non-privileged roles)
GRANT USAGE ON SCHEMA public TO support_agent, data_officer;
GRANT SELECT ON v_customer_masked TO support_agent, data_officer;
REVOKE ALL ON customer_pii FROM support_agent;

-- ----------------------------------------------------------------------------
-- Step 6: Demonstration & Verification
-- ----------------------------------------------------------------------------

-- -----------------------------------------------------
-- Demo A: Querying as Unprivileged Support Agent
-- -----------------------------------------------------
SET ROLE support_agent;
SELECT '--- DEMO A: Support Agent View (Masked PII Data) ---' AS role_context;
SELECT customer_id, full_name, email, phone_number, credit_card_pan, ssn FROM v_customer_masked;

-- -----------------------------------------------------
-- Demo B: Direct Base Table Access Attempt (Should Fail)
-- -----------------------------------------------------
SELECT '--- DEMO B: Support Agent Base Table Access Attempt ---' AS role_context;
DO $$
BEGIN
    PERFORM * FROM customer_pii;
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'Access Denied to raw base table! Error: %', SQLERRM;
END $$;

-- -----------------------------------------------------
-- Demo C: Querying as Privileged Data Officer
-- -----------------------------------------------------
SET ROLE data_officer;
SELECT '--- DEMO C: Data Officer View (Full Unmasked Data) ---' AS role_context;
SELECT customer_id, full_name, email, phone_number, credit_card_pan, ssn FROM v_customer_masked;

-- Reset role back to session default
RESET ROLE;