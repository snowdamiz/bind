-- JSONB indexes registry metadata. Keep the exact source checked by the publish
-- gate for replay, including number spelling and object member order. Rows
-- written before the gate have no source receipt.
ALTER TABLE public.registry_parser_specs
    ADD COLUMN spec_source text,
    ADD CONSTRAINT registry_parser_specs_source_matches
        CHECK (spec_source IS NULL OR spec_source::jsonb = spec);
