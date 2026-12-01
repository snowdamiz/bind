DO $$
DECLARE
    role_name text;
BEGIN
    FOREACH role_name IN ARRAY ARRAY['bind_loader', 'bind_worker'] LOOP
        IF EXISTS (SELECT FROM pg_roles WHERE rolname = role_name) THEN
            EXECUTE format('REVOKE UPDATE (drain_token_count) ON public.registry_shape_clusters FROM %I', role_name);
        END IF;
    END LOOP;
END;
$$;

CREATE INDEX registry_shape_clusters_drain_idx
    ON public.registry_shape_clusters (project_id, service, drain_token_count, first_seen_at, signature)
    WHERE drain_branch IS NOT NULL;
DROP INDEX public.registry_shape_clusters_drain_tail_idx;
DROP INDEX public.registry_shape_clusters_drain_head_idx;
ALTER TABLE public.registry_shape_clusters DROP COLUMN drain_tail_key, DROP COLUMN drain_head_key;
DROP FUNCTION public.registry_drain_tail(jsonb);
DROP FUNCTION public.registry_drain_tail_token(jsonb);
DROP FUNCTION public.registry_drain_head(jsonb);
DROP FUNCTION public.registry_drain_identifier(jsonb);
