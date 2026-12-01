-- Legacy specs have creation times and snapshot versions, but no recorded publication time.
ALTER TABLE public.registry_parser_specs ADD COLUMN published_at timestamptz;

CREATE INDEX registry_parser_specs_published_idx
    ON public.registry_parser_specs (project_id, published_at, template_id COLLATE "C", version)
    INCLUDE (event_type_id)
    WHERE published_at IS NOT NULL;
