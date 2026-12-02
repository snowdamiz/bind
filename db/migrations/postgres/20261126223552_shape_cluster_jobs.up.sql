ALTER TABLE public.registry_shape_clusters
    ADD COLUMN drain_branch text,
    ADD COLUMN drain_token_count integer,
    ADD COLUMN enqueued_at timestamptz,
    ADD CONSTRAINT registry_shape_clusters_drain_pattern CHECK (
        (drain_branch IS NULL AND drain_token_count IS NULL)
        OR (drain_branch IS NOT NULL AND drain_token_count IS NOT NULL AND drain_token_count > 0
            AND CASE WHEN jsonb_typeof(pattern -> 'tokens') = 'array'
                THEN jsonb_array_length(pattern -> 'tokens') = drain_token_count ELSE false END)
    );

CREATE INDEX registry_shape_clusters_drain_idx
    ON public.registry_shape_clusters (project_id, service, drain_token_count, first_seen_at, signature)
    WHERE drain_branch IS NOT NULL;
CREATE INDEX registry_shape_clusters_enqueued_idx
    ON public.registry_shape_clusters (project_id, enqueued_at)
    WHERE enqueued_at IS NOT NULL;
CREATE INDEX registry_shape_clusters_due_idx
    ON public.registry_shape_clusters (project_id, first_seen_at, service, signature)
    WHERE template_id IS NULL AND enqueued_at IS NULL AND record_count >= 2;

-- Loader rec_seq is globally unique and covers the full unsigned 64-bit range.
CREATE TABLE public.registry_shape_observations (
    project_id bigint NOT NULL,
    rec_seq numeric NOT NULL CHECK (rec_seq BETWEEN 1 AND 18446744073709551615 AND scale(rec_seq) = 0),
    service text NOT NULL,
    signature text NOT NULL,
    PRIMARY KEY (project_id, rec_seq),
    FOREIGN KEY (project_id, service, signature)
        REFERENCES public.registry_shape_clusters (project_id, service, signature) ON DELETE CASCADE
);

CREATE INDEX registry_shape_observations_cluster_idx
    ON public.registry_shape_observations (project_id, service, signature);

ALTER TABLE public.registry_shape_observations ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.registry_shape_observations FORCE ROW LEVEL SECURITY;
CREATE POLICY registry_shape_observations_scope ON public.registry_shape_observations
    USING (project_id = nullif(current_setting('bind.project_id', true), '')::bigint);

DO $$
BEGIN
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'bind_loader') THEN
        GRANT SELECT, INSERT ON public.registry_shape_observations TO bind_loader;
        GRANT UPDATE (enqueued_at) ON public.registry_shape_clusters TO bind_loader;
    END IF;
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'bind_worker') THEN
        GRANT UPDATE (enqueued_at) ON public.registry_shape_clusters TO bind_worker;
    END IF;
END;
$$;
