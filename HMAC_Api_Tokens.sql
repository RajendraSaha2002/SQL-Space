

CREATE EXTENSION IF NOT EXISTS pgcrypto;

CREATE SCHEMA IF NOT EXISTS api;

-- -------------------------------------------------------------------
-- Session table
-- -------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS api.token_sessions (
    token_id uuid PRIMARY KEY,

    payload jsonb NOT NULL,

    expires_at timestamptz NOT NULL,

    signature bytea NOT NULL,

    issued_at timestamptz NOT NULL DEFAULT clock_timestamp(),

    revoked_at timestamptz,

    last_validated_at timestamptz
);

CREATE INDEX IF NOT EXISTS token_sessions_expires_index
ON api.token_sessions(expires_at);

CREATE INDEX IF NOT EXISTS token_sessions_active_index
ON api.token_sessions(token_id)
WHERE revoked_at IS NULL;

REVOKE ALL ON api.token_sessions FROM PUBLIC;

-- -------------------------------------------------------------------
-- Base64URL helper functions
-- -------------------------------------------------------------------

CREATE OR REPLACE FUNCTION api.base64url_encode(value bytea)
RETURNS text
LANGUAGE sql
IMMUTABLE
STRICT
PARALLEL SAFE
AS $$
    SELECT translate(
        rtrim(encode(value, 'base64'), '='),
        '+/',
        '-_'
    );
$$;

CREATE OR REPLACE FUNCTION api.base64url_decode(value text)
RETURNS bytea
LANGUAGE sql
IMMUTABLE
STRICT
PARALLEL SAFE
AS $$
    SELECT decode(
        translate(value, '-_', '+/')
        || repeat('=', (4 - length(value) % 4) % 4),
        'base64'
    );
$$;

-- -------------------------------------------------------------------
-- Security helpers
-- -------------------------------------------------------------------

CREATE OR REPLACE FUNCTION api.token_secret()
RETURNS text
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = api, pg_catalog
AS $$
DECLARE
    secret_value text;
BEGIN
    secret_value := current_setting('api.token_secret', true);

    IF secret_value IS NULL OR secret_value = '' THEN
        RAISE EXCEPTION
            'api.token_secret is not set for this session';
    END IF;

    RETURN secret_value;
END;
$$;

/*
 * Compares every byte without stopping at the first mismatch.
 */
CREATE OR REPLACE FUNCTION api.secure_bytea_equal(
    first_value bytea,
    second_value bytea
)
RETURNS boolean
LANGUAGE plpgsql
IMMUTABLE
STRICT
AS $$
DECLARE
    difference integer := 0;
    position integer;
BEGIN
    IF octet_length(first_value) <> octet_length(second_value) THEN
        RETURN false;
    END IF;

    FOR position IN 0 .. octet_length(first_value) - 1 LOOP
        difference := difference
            | (
                get_byte(first_value, position)
                # get_byte(second_value, position)
            );
    END LOOP;

    RETURN difference = 0;
END;
$$;

CREATE OR REPLACE FUNCTION api.compute_signature(
    signing_input text
)
RETURNS bytea
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = api, pg_catalog
AS $$
    SELECT public.hmac(
        convert_to(signing_input, 'UTF8'),
        convert_to(api.token_secret(), 'UTF8'),
        'sha256'
    );
$$;

-- -------------------------------------------------------------------
-- Token issuance
-- -------------------------------------------------------------------

CREATE OR REPLACE FUNCTION api.issue_token(
    input_payload jsonb,
    valid_for_minutes integer DEFAULT 30
)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = api, pg_catalog
AS $$
DECLARE
    new_token_id uuid := public.gen_random_uuid();

    expires_value timestamptz;
    expiry_epoch bigint;

    final_payload jsonb;
    payload_text text;
    payload_base64url text;

    signing_input text;
    token_signature bytea;
    signature_base64url text;
BEGIN
    IF input_payload IS NULL
       OR jsonb_typeof(input_payload) <> 'object' THEN
        RAISE EXCEPTION 'Token payload must be a JSON object';
    END IF;

    IF valid_for_minutes < 1 OR valid_for_minutes > 1440 THEN
        RAISE EXCEPTION
            'Token lifetime must be between 1 and 1440 minutes';
    END IF;

    expires_value := clock_timestamp()
        + valid_for_minutes * interval '1 minute';

    expiry_epoch := extract(epoch FROM expires_value)::bigint;

    /*
     * Remove caller-supplied identity/expiry fields and replace them
     * with server-controlled values.
     */
    final_payload :=
        (input_payload - 'jti' - 'iat' - 'exp')
        || jsonb_build_object(
            'jti', new_token_id,
            'iat', extract(epoch FROM clock_timestamp())::bigint,
            'exp', expiry_epoch
        );

    payload_text := final_payload::text;

    payload_base64url := api.base64url_encode(
        convert_to(payload_text, 'UTF8')
    );

    /*
     * HMAC input is payload + expiry.
     */
    signing_input := payload_base64url || '.' || expiry_epoch::text;

    token_signature := api.compute_signature(signing_input);

    signature_base64url := api.base64url_encode(token_signature);

    INSERT INTO api.token_sessions (
        token_id,
        payload,
        expires_at,
        signature
    )
    VALUES (
        new_token_id,
        final_payload,
        expires_value,
        token_signature
    );

    RETURN payload_base64url
        || '.'
        || expiry_epoch::text
        || '.'
        || signature_base64url;
END;
$$;

-- -------------------------------------------------------------------
-- Token validation
-- -------------------------------------------------------------------

/*
 * Returns verified payload JSON, or NULL if invalid, expired, revoked,
 * malformed, or signed with an incorrect key.
 */
CREATE OR REPLACE FUNCTION api.validate_token(
    input_token text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = api, pg_catalog
AS $$
DECLARE
    token_parts text[];

    payload_base64url text;
    expiry_text text;
    signature_base64url text;

    payload_json jsonb;
    payload_text text;

    expiry_epoch bigint;
    expiry_value timestamptz;

    signing_input text;
    supplied_signature bytea;
    expected_signature bytea;

    parsed_token_id uuid;

    stored_session api.token_sessions%ROWTYPE;
BEGIN
    IF input_token IS NULL THEN
        RETURN NULL;
    END IF;

    token_parts := string_to_array(input_token, '.');

    IF cardinality(token_parts) <> 3 THEN
        RETURN NULL;
    END IF;

    payload_base64url := token_parts[1];
    expiry_text := token_parts[2];
    signature_base64url := token_parts[3];

    IF payload_base64url = ''
       OR expiry_text = ''
       OR signature_base64url = '' THEN
        RETURN NULL;
    END IF;

    IF expiry_text !~ '^[0-9]+$' THEN
        RETURN NULL;
    END IF;

    expiry_epoch := expiry_text::bigint;
    expiry_value := to_timestamp(expiry_epoch);

    payload_text := convert_from(
        api.base64url_decode(payload_base64url),
        'UTF8'
    );

    payload_json := payload_text::jsonb;

    IF jsonb_typeof(payload_json) <> 'object' THEN
        RETURN NULL;
    END IF;

    IF NOT (payload_json ? 'jti')
       OR NOT (payload_json ? 'exp') THEN
        RETURN NULL;
    END IF;

    parsed_token_id := (payload_json ->> 'jti')::uuid;

    /*
     * Verify that the signed payload expiration matches the separate
     * expiry component.
     */
    IF (payload_json ->> 'exp')::bigint <> expiry_epoch THEN
        RETURN NULL;
    END IF;

    signing_input := payload_base64url || '.' || expiry_text;

    supplied_signature := api.base64url_decode(signature_base64url);
    expected_signature := api.compute_signature(signing_input);

    IF NOT api.secure_bytea_equal(
        supplied_signature,
        expected_signature
    ) THEN
        RETURN NULL;
    END IF;

    /*
     * HMAC is valid. Now validate server-side session state.
     */
    SELECT *
    INTO stored_session
    FROM api.token_sessions
    WHERE token_id = parsed_token_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RETURN NULL;
    END IF;

    IF stored_session.revoked_at IS NOT NULL THEN
        RETURN NULL;
    END IF;

    IF stored_session.expires_at <= clock_timestamp()
       OR expiry_value <= clock_timestamp() THEN
        RETURN NULL;
    END IF;

    IF stored_session.payload <> payload_json THEN
        RETURN NULL;
    END IF;

    IF NOT api.secure_bytea_equal(
        stored_session.signature,
        supplied_signature
    ) THEN
        RETURN NULL;
    END IF;

    UPDATE api.token_sessions
    SET last_validated_at = clock_timestamp()
    WHERE token_id = parsed_token_id;

    RETURN payload_json;

EXCEPTION
    WHEN OTHERS THEN
        /*
         * Malformed Base64, JSON, UUID, or timestamp must not validate.
         */
        RETURN NULL;
END;
$$;

-- -------------------------------------------------------------------
-- Token revocation and cleanup
-- -------------------------------------------------------------------

CREATE OR REPLACE FUNCTION api.revoke_token(
    input_token text
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = api, pg_catalog
AS $$
DECLARE
    verified_payload jsonb;
    target_token_id uuid;
BEGIN
    verified_payload := api.validate_token(input_token);

    IF verified_payload IS NULL THEN
        RETURN false;
    END IF;

    target_token_id := (verified_payload ->> 'jti')::uuid;

    UPDATE api.token_sessions
    SET revoked_at = clock_timestamp()
    WHERE token_id = target_token_id
      AND revoked_at IS NULL;

    RETURN FOUND;
END;
$$;

/*
 * Deletes expired/revoked sessions older than the requested retention.
 */
CREATE OR REPLACE FUNCTION api.cleanup_expired_tokens(
    retain_for interval DEFAULT interval '7 days'
)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = api, pg_catalog
AS $$
DECLARE
    deleted_count integer;
BEGIN
    DELETE FROM api.token_sessions
    WHERE expires_at < clock_timestamp() - retain_for
       OR (
            revoked_at IS NOT NULL
            AND revoked_at < clock_timestamp() - retain_for
       );

    GET DIAGNOSTICS deleted_count = ROW_COUNT;

    RETURN deleted_count;
END;
$$;

REVOKE ALL ON FUNCTION api.token_secret() FROM PUBLIC;
REVOKE ALL ON FUNCTION api.compute_signature(text) FROM PUBLIC;
REVOKE ALL ON FUNCTION api.secure_bytea_equal(bytea, bytea) FROM PUBLIC;

-- -------------------------------------------------------------------
-- Demo session key and demo queries
-- -------------------------------------------------------------------

/*
 * DEMO ONLY.
 * Use a secret manager/KMS in production.
 */
SELECT set_config(
    'api.token_secret',
    'demo-api-token-secret-do-not-use-in-production',
    false
);

CREATE TEMP TABLE demo_tokens (
    token text NOT NULL
);

INSERT INTO demo_tokens(token)
SELECT api.issue_token(
    jsonb_build_object(
        'sub', 'alice',
        'scope', jsonb_build_array('read:reports', 'write:notes'),
        'role', 'analyst'
    ),
    30
);

-- Display issued signed token.
SELECT token
FROM demo_tokens;

-- Validate token and return trusted payload.
SELECT api.validate_token(token) AS verified_payload
FROM demo_tokens;

-- Revoke token.
SELECT api.revoke_token(token) AS token_revoked
FROM demo_tokens;

-- Revoked token now validates as NULL.
SELECT api.validate_token(token) AS payload_after_revocation
FROM demo_tokens;

-- View server-side token state.
SELECT
    token_id,
    payload,
    expires_at,
    issued_at,
    revoked_at,
    last_validated_at
FROM api.token_sessions
ORDER BY issued_at DESC;

-- -------------------------------------------------------------------
-- Optional pg_cron cleanup design
-- -------------------------------------------------------------------

/*
 * pg_cron is optional and is intentionally not created by this script.
 * If pg_cron is already installed and configured by a DBA:
 *
 * SELECT cron.schedule(
 *     'api-token-cleanup',
 *     '15 3 * * *',
 *     $$SELECT api.cleanup_expired_tokens(interval '7 days');$$
 * );
 */