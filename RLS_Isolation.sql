
-- Step 1: Create Database Roles
-- ----------------------------------------------------------------------------
DO $$ 
BEGIN
    -- Application role used by backend services for standard tenants
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'app_tenant_user') THEN
        CREATE ROLE app_tenant_user WITH LOGIN PASSWORD 'tenant_password';
    END IF;

    -- Platform Administrator role designed to bypass tenant RLS policies
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'platform_admin') THEN
        CREATE ROLE platform_admin WITH LOGIN BYPASSRLS PASSWORD 'admin_password';
    END IF;
END $$;

-- ----------------------------------------------------------------------------
-- Step 2: Create Multi-Tenant SaaS Schema & Tables
-- ----------------------------------------------------------------------------
DROP TABLE IF EXISTS tenant_documents CASCADE;
DROP TABLE IF EXISTS tenants CASCADE;

CREATE TABLE tenants (
    tenant_id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    company_name TEXT NOT NULL UNIQUE,
    created_at TIMESTAMPTZ DEFAULT clock_timestamp()
);

CREATE TABLE tenant_documents (
    doc_id SERIAL PRIMARY KEY,
    tenant_id UUID NOT NULL REFERENCES tenants(tenant_id) ON DELETE CASCADE,
    title TEXT NOT NULL,
    confidential_data TEXT NOT NULL,
    created_at TIMESTAMPTZ DEFAULT clock_timestamp()
);

-- Grant appropriate permissions to roles
GRANT USAGE ON SCHEMA public TO app_tenant_user, platform_admin;
GRANT SELECT, INSERT, UPDATE, DELETE ON tenants, tenant_documents TO app_tenant_user, platform_admin;
GRANT USAGE, SELECT ON SEQUENCE tenant_documents_doc_id_seq TO app_tenant_user, platform_admin;

-- ----------------------------------------------------------------------------
-- Step 3: Enable and Enforce Row-Level Security (RLS)
-- ----------------------------------------------------------------------------
ALTER TABLE tenant_documents ENABLE ROW LEVEL SECURITY;

-- Enforce RLS even on the table owner to guarantee security compliance
ALTER TABLE tenant_documents FORCE ROW LEVEL SECURITY;

-- ----------------------------------------------------------------------------
-- Step 4: Define RLS Policies
-- ----------------------------------------------------------------------------
-- Drop existing policies if any
DROP POLICY IF EXISTS tenant_isolation_policy ON tenant_documents;
DROP POLICY IF EXISTS admin_bypass_policy ON tenant_documents;

-- Policy 1: Tenant Isolation Policy keyed on session variable 'app.tenant_id'
-- Use NULLIF / true parameter in current_setting to prevent errors if variable is unset
CREATE POLICY tenant_isolation_policy ON tenant_documents
    FOR ALL
    TO app_tenant_user
    USING (
        tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid
    )
    WITH CHECK (
        tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid
    );

-- Policy 2: Platform Admin Bypass Policy (Can view/manage all records)
CREATE POLICY admin_bypass_policy ON tenant_documents
    FOR ALL
    TO platform_admin
    USING (true)
    WITH CHECK (true);

-- ----------------------------------------------------------------------------
-- Step 5: Seed Test Data (Executed as Table Owner)
-- ----------------------------------------------------------------------------
-- Insert Tenants
INSERT INTO tenants (company_name) VALUES ('Acme Corp') RETURNING tenant_id;
INSERT INTO tenants (company_name) VALUES ('Stark Industries') RETURNING tenant_id;

-- Seed document records for Acme Corp and Stark Industries
DO $$
DECLARE
    v_acme_id UUID;
    v_stark_id UUID;
BEGIN
    SELECT tenant_id INTO v_acme_id FROM tenants WHERE company_name = 'Acme Corp';
    SELECT tenant_id INTO v_stark_id FROM tenants WHERE company_name = 'Stark Industries';

    INSERT INTO tenant_documents (tenant_id, title, confidential_data) VALUES
        (v_acme_id, 'Acme Q3 Financials', 'Secret balance sheet data for Acme'),
        (v_acme_id, 'Acme Roadmap 2025', 'Proprietary product designs'),
        (v_stark_id, 'Arc Reactor Schematics', 'Top Secret Mark-85 Blueprints'),
        (v_stark_id, 'Stark Tech Contracts', 'Defense department agreements');
END $$;

-- ----------------------------------------------------------------------------
-- Step 6: Demonstration & Verification
-- ----------------------------------------------------------------------------

-- -----------------------------------------------------
-- Demo Test A: Accessing Data as Tenant A (Acme Corp)
-- -----------------------------------------------------
SET ROLE app_tenant_user;
-- Set session tenant context to Acme Corp
SELECT set_config('app.tenant_id', (SELECT tenant_id::text FROM tenants WHERE company_name = 'Acme Corp'), false);

SELECT '--- DEMO A: Current Tenant (Acme Corp) Query ---' AS test_case;
SELECT doc_id, tenant_id, title, confidential_data FROM tenant_documents;

-- -----------------------------------------------------
-- Demo Test B: Cross-Tenant Access Attack (Attempting to view Stark Industries records)
-- -----------------------------------------------------
SELECT '--- DEMO B: Cross-Tenant Access Attempt (Should Return Empty Result) ---' AS test_case;
SELECT doc_id, tenant_id, title, confidential_data 
FROM tenant_documents 
WHERE tenant_id = (SELECT tenant_id FROM tenants WHERE company_name = 'Stark Industries');

-- -----------------------------------------------------
-- Demo Test C: Cross-Tenant Insert Attack (Attempting to write to Stark Industries)
-- -----------------------------------------------------
SELECT '--- DEMO C: Cross-Tenant Write Attempt (Should Throw RLS Exception) ---' AS test_case;
DO $$
DECLARE
    v_stark_id UUID;
BEGIN
    SELECT tenant_id INTO v_stark_id FROM tenants WHERE company_name = 'Stark Industries';
    
    -- Attempting insertion into another tenant's workspace
    INSERT INTO tenant_documents (tenant_id, title, confidential_data)
    VALUES (v_stark_id, 'Illegal Document', 'Malicious Payload');
    
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'RLS Violation Blocked Write Operation! Error: %', SQLERRM;
END $$;

-- -----------------------------------------------------
-- Demo Test D: Switch Context to Tenant B (Stark Industries)
-- -----------------------------------------------------
-- Set session tenant context to Stark Industries
SELECT set_config('app.tenant_id', (SELECT tenant_id::text FROM tenants WHERE company_name = 'Stark Industries'), false);

SELECT '--- DEMO D: Current Tenant (Stark Industries) Query ---' AS test_case;
SELECT doc_id, tenant_id, title, confidential_data FROM tenant_documents;

-- -----------------------------------------------------
-- Demo Test E: Platform Administrator Query (Bypass RLS)
-- -----------------------------------------------------
SET ROLE platform_admin;
-- Admin does not need to set 'app.tenant_id' context
RESET app.tenant_id;

SELECT '--- DEMO E: Platform Admin Global Overview ---' AS test_case;
SELECT doc_id, tenant_id, title, confidential_data FROM tenant_documents;

-- Reset session state back to superuser/owner
RESET ROLE;