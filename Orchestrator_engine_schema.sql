DROP TABLE IF EXISTS job_logs CASCADE;
DROP TABLE IF EXISTS job_attempts CASCADE;
DROP TABLE IF EXISTS job_deps CASCADE;
DROP TABLE IF EXISTS jobs CASCADE;
DROP TABLE IF EXISTS pipelines CASCADE;

CREATE EXTENSION IF NOT EXISTS "uuid-ossp";

-- Pipelines Table with Idempotency Support
CREATE TABLE pipelines (
    id UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    name VARCHAR(128) NOT NULL,
    idempotency_key VARCHAR(128) UNIQUE,
    status VARCHAR(32) NOT NULL DEFAULT 'PENDING'
        CHECK (status IN ('PENDING', 'RUNNING', 'COMPLETED', 'FAILED')),
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- Authoritative Job State Machine
CREATE TABLE jobs (
    id UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    pipeline_id UUID NOT NULL REFERENCES pipelines(id) ON DELETE CASCADE,
    name VARCHAR(128) NOT NULL,
    command TEXT NOT NULL,
    args JSONB NOT NULL DEFAULT '[]'::jsonb,
    status VARCHAR(32) NOT NULL DEFAULT 'BLOCKED'
        CHECK (status IN ('BLOCKED', 'READY', 'RUNNING', 'COMPLETED', 'FAILED', 'DEAD_LETTER')),
    priority INT NOT NULL DEFAULT 100,
    max_retries INT NOT NULL DEFAULT 3,
    retry_count INT NOT NULL DEFAULT 0,
    timeout_ms INT NOT NULL DEFAULT 30000,
    output_cap_bytes INT NOT NULL DEFAULT 1048576, -- 1MB cap
    assigned_worker_id VARCHAR(64),
    lease_expires_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_jobs_scheduler ON jobs(status, priority DESC, created_at ASC)
    WHERE status = 'READY';

-- Directed Acyclic Graph Edge Dependencies
CREATE TABLE job_deps (
    parent_job_id UUID NOT NULL REFERENCES jobs(id) ON DELETE CASCADE,
    child_job_id UUID NOT NULL REFERENCES jobs(id) ON DELETE CASCADE,
    PRIMARY KEY (parent_job_id, child_job_id)
);

CREATE TABLE job_attempts (
    id BIGSERIAL PRIMARY KEY,
    job_id UUID NOT NULL REFERENCES jobs(id) ON DELETE CASCADE,
    attempt_number INT NOT NULL,
    worker_id VARCHAR(64) NOT NULL,
    exit_code INT,
    error_message TEXT,
    started_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    finished_at TIMESTAMPTZ
);

CREATE TABLE job_logs (
    id BIGSERIAL PRIMARY KEY,
    job_id UUID NOT NULL REFERENCES jobs(id) ON DELETE CASCADE,
    attempt_number INT NOT NULL,
    stream VARCHAR(8) NOT NULL CHECK (stream IN ('STDOUT', 'STDERR', 'SYSTEM')),
    chunk TEXT NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_job_logs_stream ON job_logs(job_id, attempt_number, id ASC);

-- Trigger: When a job completes, unblock child dependencies whose parents are all satisfied
CREATE OR REPLACE FUNCTION resolve_job_dependencies() RETURNS TRIGGER AS $$
DECLARE
    v_child RECORD;
    v_unsatisfied_count INT;
BEGIN
    IF NEW.status = 'COMPLETED' AND OLD.status != 'COMPLETED' THEN
        FOR v_child IN SELECT child_job_id FROM job_deps WHERE parent_job_id = NEW.id LOOP
            SELECT COUNT(*) INTO v_unsatisfied_count
            FROM job_deps jd
            JOIN jobs j ON jd.parent_job_id = j.id
            WHERE jd.child_job_id = v_child.child_job_id AND j.status != 'COMPLETED';

            IF v_unsatisfied_count = 0 THEN
                UPDATE jobs 
                SET status = 'READY', updated_at = NOW() 
                WHERE id = v_child.child_job_id AND status = 'BLOCKED';
            END IF;
        END LOOP;

        -- Update Pipeline completion status if all jobs are finished
        IF NOT EXISTS (SELECT 1 FROM jobs WHERE pipeline_id = NEW.pipeline_id AND status != 'COMPLETED') THEN
            UPDATE pipelines SET status = 'COMPLETED', updated_at = NOW() WHERE id = NEW.pipeline_id;
        END IF;
    END IF;

    -- Fail pipeline if a job reaches dead-letter state
    IF NEW.status = 'DEAD_LETTER' AND OLD.status != 'DEAD_LETTER' THEN
        UPDATE pipelines SET status = 'FAILED', updated_at = NOW() WHERE id = NEW.pipeline_id;
    END IF;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_resolve_deps
AFTER UPDATE OF status ON jobs
FOR EACH ROW
EXECUTE FUNCTION resolve_job_dependencies();

-- Trigger: Notify Scheduler on READY and notify Web Gateway on log chunks
CREATE OR REPLACE FUNCTION notify_job_lifecycle() RETURNS TRIGGER AS $$
BEGIN
    IF NEW.status = 'READY' AND (OLD.status IS NULL OR OLD.status != 'READY') THEN
        PERFORM pg_notify('job_ready', NEW.id::text);
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_notify_job_ready
AFTER INSERT OR UPDATE OF status ON jobs
FOR EACH ROW
EXECUTE FUNCTION notify_job_lifecycle();

CREATE OR REPLACE FUNCTION notify_log_insertion() RETURNS TRIGGER AS $$
BEGIN
    PERFORM pg_notify('job_logs_' || NEW.job_id::text, json_build_object(
        'job_id', NEW.job_id,
        'stream', NEW.stream,
        'chunk', NEW.chunk,
        'created_at', NEW.created_at
    )::text);
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_notify_log
AFTER INSERT ON job_logs
FOR EACH ROW
EXECUTE FUNCTION notify_log_insertion();