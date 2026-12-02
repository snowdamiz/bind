DROP POLICY audit_log_account_purge ON public.audit_log;
ALTER TABLE public.audit_log
    DROP CONSTRAINT audit_log_org_id_fkey,
    ADD CONSTRAINT audit_log_org_id_fkey
        FOREIGN KEY (org_id) REFERENCES public.organizations (id) ON DELETE CASCADE;
