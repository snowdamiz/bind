-- Receipts are retained for the life of the organization (§2, §13 and §14).
-- FK cascades bypass the audit table's DELETE grants and RLS; block organization
-- deletion while any audit rows remain. Project IDs remain historical facts.
ALTER TABLE public.audit_log
    DROP CONSTRAINT audit_log_org_id_fkey,
    ADD CONSTRAINT audit_log_org_id_fkey
        FOREIGN KEY (org_id) REFERENCES public.organizations (id) ON DELETE RESTRICT;

-- Account-purge contract for T10.7: only after separately authorizing permanent
-- account closure, delete the entire non-platform chain and then its organization
-- in one transaction scoped to that organization. A concurrent append can cause
-- the FK check to fail; roll back the entire transaction and retry once safe.
--
-- The migration owner has NOCREATEROLE. As with the gateway policy, reserve the
-- role name without requiring it to exist. This migration creates no login and
-- grants no privileges. Before enabling account purge, trusted deployment must
-- provision bind_account_purge as a dedicated non-owner, NOBYPASSRLS authority
-- with SELECT/DELETE on audit_log and organizations, no UPDATE/TRUNCATE on
-- audit_log, and no membership or callable purge path for routine service roles.
-- The purge authority is trusted to delete only complete authorized account
-- chains. It is not the project/subject deletion worker or an age-based retention job.
CREATE POLICY audit_log_account_purge ON public.audit_log
    FOR DELETE USING (
        current_user = 'bind_account_purge'
        AND org_id = nullif(current_setting('bind.org_id', true), '')::uuid
    );
