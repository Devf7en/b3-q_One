-- Controlled migration for the explicitly supported pre-expiry governance schema.
-- Run ONLY after inventory review and a backup, with migration-owner privileges.
-- Requires existing request/audit tables, tenant policies and immutable audit trigger.
-- Transactional: failure rolls back all DDL and data changes.
BEGIN;
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';
LOCK TABLE one_runtime.governance_requests IN ACCESS EXCLUSIVE MODE;
DO $guard$
BEGIN
 IF NOT EXISTS (SELECT 1 FROM information_schema.columns
  WHERE table_schema='one_runtime' AND table_name='governance_requests'
  AND column_name='created_at')
 OR EXISTS (SELECT 1 FROM information_schema.columns
  WHERE table_schema='one_runtime' AND table_name='governance_requests'
  AND column_name='expires_at')
 THEN RAISE EXCEPTION 'Unsupported migration source schema'; END IF;
 IF NOT (SELECT relrowsecurity AND relforcerowsecurity
  FROM pg_class WHERE oid='one_runtime.governance_requests'::regclass)
 THEN RAISE EXCEPTION 'Request RLS protections required'; END IF;
 IF NOT (SELECT relrowsecurity AND relforcerowsecurity
  FROM pg_class WHERE oid='one_runtime.governance_audit'::regclass)
 THEN RAISE EXCEPTION 'Audit RLS protections required'; END IF;
 IF NOT EXISTS (SELECT 1 FROM pg_trigger
  WHERE tgrelid='one_runtime.governance_audit'::regclass
  AND tgname='governance_audit_immutable' AND tgenabled<>'D')
 THEN RAISE EXCEPTION 'Immutable audit trigger required'; END IF;
END $guard$;
ALTER TABLE one_runtime.governance_requests
 ADD COLUMN expires_at timestamptz;
-- Existing pending requests are made ineligible for approval, rather than
-- silently extending their authorization. A separate reviewed operation
-- must handle expiry transitions and audit events.
UPDATE one_runtime.governance_requests
 SET expires_at = CASE WHEN status='pending'
  THEN now() - interval '1 second'
  ELSE COALESCE(decided_at,created_at,now()) END;
ALTER TABLE one_runtime.governance_requests
 ALTER COLUMN expires_at SET DEFAULT (now() + interval '24 hours'),
 ALTER COLUMN expires_at SET NOT NULL;
-- Explicit fixture constraint names; unknown source versions fail closed.
ALTER TABLE one_runtime.governance_requests
 DROP CONSTRAINT governance_requests_status_legacy,
 DROP CONSTRAINT governance_requests_lifecycle_legacy,
 ADD CONSTRAINT governance_requests_status_v2 CHECK(status IN ('pending','approved','rejected','expired')),
 ADD CONSTRAINT governance_requests_lifecycle_v2 CHECK(
 (status='pending' AND decided_by IS NULL AND decided_at IS NULL)
 OR (status IN ('approved','rejected') AND decided_by IS NOT NULL AND decided_at IS NOT NULL)
 OR (status='expired' AND decided_by IS NULL AND decided_at IS NOT NULL)),
 ADD CONSTRAINT governance_requests_no_self_approval_v2 CHECK(decided_by IS NULL OR decided_by<>requested_by);
ALTER TABLE one_runtime.governance_audit
 DROP CONSTRAINT governance_audit_event_legacy,
 ADD CONSTRAINT governance_audit_event_v2 CHECK(event IN ('registered','approved','rejected','expired'));
COMMIT;
