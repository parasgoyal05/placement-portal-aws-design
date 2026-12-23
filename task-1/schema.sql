
-- Placement Portal: PostgreSQL application table and required queries.
--
-- Assumption: A student may submit only one application per job.
-- The UNIQUE(student_id, job_id) constraint prevents duplicate applications,
-- including simultaneous submissions and retries caused by slow connections.

CREATE TABLE IF NOT EXISTS applications (
    application_id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    student_id BIGINT NOT NULL,
    job_id BIGINT NOT NULL,

    status TEXT NOT NULL DEFAULT 'SUBMITTED'
        CHECK (status IN (
            'SUBMITTED',
            'UNDER_REVIEW',
            'SHORTLISTED',
            'REJECTED',
            'WITHDRAWN'
        )),

    submitted_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,

    CONSTRAINT uq_applications_student_job
        UNIQUE (student_id, job_id)
);

-- NOTE:
-- updated_at is not automatically changed by PostgreSQL.
-- Maintain it through application logic or a BEFORE UPDATE trigger
-- whenever an application record is modified.


-- ============================================================
-- 1. INSERT / RETRY-SAFE APPLICATION SUBMISSION
-- ============================================================
-- Parameters:
-- $1 = student_id
-- $2 = job_id
--
-- Execute both statements in the same transaction.
--
-- If the application is new, INSERT creates it.
-- If the student has already applied, ON CONFLICT DO NOTHING
-- prevents a duplicate record.
--
-- The SELECT returns the existing or newly created application.
--
-- Under PostgreSQL's default READ COMMITTED isolation level,
-- the SELECT is a separate SQL command and receives a fresh snapshot.
-- This allows it to see a row committed by a concurrent transaction.

BEGIN;

INSERT INTO applications (student_id, job_id)
VALUES ($1, $2)
ON CONFLICT (student_id, job_id) DO NOTHING;

SELECT
    application_id,
    student_id,
    job_id,
    status,
    submitted_at
FROM applications
WHERE student_id = $1
  AND job_id = $2;

COMMIT;


-- ============================================================
-- 2. LATEST 20 APPLICATIONS FOR A JOB
-- ============================================================
-- Parameter:
-- $1 = job_id
--
-- Returns the 20 most recently submitted applications.
-- application_id provides deterministic ordering when timestamps match.

SELECT
    application_id,
    student_id,
    job_id,
    status,
    submitted_at
FROM applications
WHERE job_id = $1
ORDER BY submitted_at DESC, application_id DESC
LIMIT 20;


-- ============================================================
-- 3. INDEX FOR LATEST APPLICATIONS QUERY
-- ============================================================
--
-- The UNIQUE(student_id, job_id) constraint creates an index
-- starting with student_id.
--
-- That index is not optimal for queries filtering by job_id
-- and ordering by submitted_at.
--
-- This separate index starts with job_id and includes the
-- sorting columns in descending order, helping PostgreSQL
-- retrieve the latest 20 applications efficiently.

CREATE INDEX IF NOT EXISTS idx_applications_job_latest
    ON applications (
        job_id,
        submitted_at DESC,
        application_id DESC
    );


-- ============================================================
-- 4. INDEX VALIDATION
-- ============================================================
-- Run against representative test data to inspect the query plan.
-- PostgreSQL may still choose a sequential scan for small tables.

-- EXPLAIN (ANALYZE, BUFFERS)
-- SELECT
--     application_id,
--     student_id,
--     job_id,
--     status,
--     submitted_at
-- FROM applications
-- WHERE job_id = 12345
-- ORDER BY submitted_at DESC, application_id DESC
-- LIMIT 20;


-- ============================================================
-- 5. CONCURRENCY AND RETRY-SAFETY GUARANTEE
-- ============================================================
--
-- The UNIQUE(student_id, job_id) constraint is enforced by PostgreSQL.
--
-- If two requests attempt to create an application for the same
-- student and job simultaneously:
--
-- 1. PostgreSQL allows only one logical application to be created.
-- 2. The conflicting INSERT waits for the competing transaction
--    when necessary.
-- 3. ON CONFLICT DO NOTHING prevents the duplicate insertion.
-- 4. The subsequent SELECT retrieves the existing application.
--
-- Therefore, repeated requests and concurrent submissions cannot
-- create multiple applications for the same student-job pair.


-- ============================================================
-- 6. DATABASE BACKUP AND RESTORE TEST PROCEDURE
-- ============================================================
--
-- Perform these steps in a non-production environment:
--
-- 1. Enable automated Amazon RDS backups and point-in-time recovery
--    with a retention period aligned with recovery objectives.
--
-- 2. Restore a snapshot or perform a point-in-time recovery (PITR)
--    to a NEW isolated test RDS instance.
--
-- 3. Verify:
--      - Database schema and migration version.
--      - Row counts.
--      - Primary key and unique constraints.
--      - Indexes.
--      - Referential integrity, where applicable.
--      - Selected records against a known test manifest.
--
-- 4. Run read/write smoke tests using test credentials and verify
--    that the application API can connect to the restored database.
--
-- 5. Record actual:
--      - RTO (Recovery Time Objective): time required to restore service.
--      - RPO (Recovery Point Objective): acceptable data-loss window.
--
-- 6. Remove the temporary restored database instance after approval.
