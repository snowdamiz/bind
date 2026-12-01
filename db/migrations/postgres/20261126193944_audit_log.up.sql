CREATE TABLE public.audit_log (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    org_id uuid REFERENCES public.organizations (id) ON DELETE CASCADE,
    scope_id uuid GENERATED ALWAYS AS (
        coalesce(org_id, '00000000-0000-0000-0000-000000000000'::uuid)
    ) STORED NOT NULL,
    -- Project and actor IDs are historical facts. They survive project and user deletion.
    project_id bigint CHECK (
        project_id IS NULL OR (org_id IS NOT NULL AND project_id BETWEEN 1 AND 4294967295)
    ),
    actor_type text NOT NULL CHECK (actor_type IN ('user', 'api_token', 'agent', 'system', 'staff')),
    actor_id text,
    action text NOT NULL CHECK (btrim(action) <> ''),
    target_type text NOT NULL CHECK (btrim(target_type) <> ''),
    target_id text,
    client_address inet,
    user_agent text,
    metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    previous_hash bytea CHECK (octet_length(previous_hash) = 32),
    hash bytea NOT NULL CHECK (octet_length(hash) = 32),
    UNIQUE (scope_id, hash),
    UNIQUE NULLS NOT DISTINCT (scope_id, previous_hash),
    FOREIGN KEY (scope_id, previous_hash) REFERENCES public.audit_log (scope_id, hash)
);

CREATE INDEX audit_log_scope_created_at_idx ON public.audit_log (scope_id, created_at DESC, id DESC);
CREATE INDEX audit_log_org_id_idx ON public.audit_log (org_id) WHERE org_id IS NOT NULL;

-- The zero UUID explicitly selects the platform chain for pre-organization events.
ALTER TABLE public.audit_log ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.audit_log FORCE ROW LEVEL SECURITY;
CREATE POLICY audit_log_read_scope ON public.audit_log
    FOR SELECT USING (scope_id = nullif(current_setting('bind.org_id', true), '')::uuid);
CREATE POLICY audit_log_append_scope ON public.audit_log
    FOR INSERT WITH CHECK (scope_id = nullif(current_setting('bind.org_id', true), '')::uuid);
REVOKE ALL ON public.audit_log FROM PUBLIC;

CREATE FUNCTION public.chain_audit_log_entry() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path = pg_catalog
AS $$
DECLARE
    entry_scope uuid := coalesce(NEW.org_id, '00000000-0000-0000-0000-000000000000'::uuid);
BEGIN
    -- Serialize appends in this scope until commit. The unique constraints also reject forks.
    PERFORM pg_advisory_xact_lock(hashtextextended(entry_scope::text, 139262055));

    SELECT entry.hash INTO NEW.previous_hash
    FROM public.audit_log AS entry
    WHERE entry.scope_id = entry_scope
        AND NOT EXISTS (
            SELECT 1 FROM public.audit_log AS successor
            WHERE successor.scope_id = entry_scope AND successor.previous_hash = entry.hash
        )
    ORDER BY entry.created_at DESC, entry.id DESC
    LIMIT 1;

    -- A fixed field order, epoch time and UTF-8 make the hash independent of session formatting.
    NEW.hash := sha256(coalesce(NEW.previous_hash, ''::bytea) || convert_to(
        jsonb_build_array(
            NEW.id, NEW.org_id, NEW.project_id, NEW.actor_type, NEW.actor_id, NEW.action,
            NEW.target_type, NEW.target_id, NEW.client_address::text, NEW.user_agent,
            NEW.metadata, extract(epoch FROM NEW.created_at)
        )::text, 'UTF8'
    ));
    RETURN NEW;
END;
$$;

CREATE TRIGGER audit_log_chain
    BEFORE INSERT ON public.audit_log
    FOR EACH ROW EXECUTE FUNCTION public.chain_audit_log_entry();
