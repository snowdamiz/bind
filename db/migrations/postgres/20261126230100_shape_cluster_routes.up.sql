CREATE FUNCTION public.registry_drain_identifier(token jsonb) RETURNS text
LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE
RETURN CASE token ->> 'kind'
    WHEN 'identifier' THEN token ->> 'text'
    WHEN 'literal' THEN substring((token ->> 'text') COLLATE "C"
        FROM '\A([A-Za-z][A-Za-z0-9]*[_-])(?:[0-9]{4,}|[0-9a-fA-F]{5,})\Z')
END;

CREATE FUNCTION public.registry_drain_head(token jsonb) RETURNS text
LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE
RETURN coalesce('identifier:' || public.registry_drain_identifier(token),
    CASE token ->> 'kind' WHEN 'literal' THEN 'literal:' || (token ->> 'text') ELSE 'masked' END);

CREATE FUNCTION public.registry_drain_tail_token(token jsonb) RETURNS text
LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE
RETURN CASE WHEN token ->> 'kind' NOT IN ('span', 'wildcard') THEN
    (CASE WHEN token ->> 'space_before' = 'true' THEN ' ' ELSE '' END)
    || (CASE WHEN token ->> 'kind' = 'literal' AND public.registry_drain_identifier(token) IS NULL
        THEN token ->> 'text' ELSE '<*>' END)
END;

CREATE FUNCTION public.registry_drain_tail(tokens jsonb) RETURNS text
LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE
RETURN public.registry_drain_tail_token(tokens -> -2) || public.registry_drain_tail_token(tokens -> -1);

-- Stored keys let RLS-scoped queries use indexed equality without evaluating
-- the route functions through the policy. The miner checks the full routes and tokens.
ALTER TABLE public.registry_shape_clusters
    ADD COLUMN drain_head_key text GENERATED ALWAYS AS (
        CASE WHEN drain_branch IS NOT NULL THEN md5(public.registry_drain_head(pattern -> 'tokens' -> 0)) END
    ) STORED,
    ADD COLUMN drain_tail_key text GENERATED ALWAYS AS (
        CASE WHEN drain_branch IS NOT NULL THEN md5(public.registry_drain_tail(pattern -> 'tokens')) END
    ) STORED;

CREATE INDEX registry_shape_clusters_drain_head_idx
    ON public.registry_shape_clusters (project_id, service, drain_head_key)
    WHERE drain_branch IS NOT NULL;
CREATE INDEX registry_shape_clusters_drain_tail_idx
    ON public.registry_shape_clusters (project_id, service, drain_tail_key)
    WHERE drain_branch IS NOT NULL;
DROP INDEX public.registry_shape_clusters_drain_idx;

DO $$
DECLARE
    role_name text;
BEGIN
    FOREACH role_name IN ARRAY ARRAY['bind_loader', 'bind_worker'] LOOP
        IF EXISTS (SELECT FROM pg_roles WHERE rolname = role_name) THEN
            EXECUTE format('GRANT UPDATE (drain_token_count) ON public.registry_shape_clusters TO %I', role_name);
        END IF;
    END LOOP;
END;
$$;
