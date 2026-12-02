CREATE TABLE public.registry_event_types (
    project_id bigint NOT NULL REFERENCES public.projects (id) ON DELETE CASCADE,
    id text NOT NULL CHECK (id COLLATE "C" ~ '^evt_[A-Za-z0-9]+$'),
    storage_id bigint GENERATED ALWAYS AS IDENTITY UNIQUE CHECK (storage_id > 0),
    name text NOT NULL CHECK (btrim(name) <> ''),
    description text,
    schema_version bigint NOT NULL DEFAULT 1 CHECK (schema_version > 0),
    PRIMARY KEY (project_id, id),
    UNIQUE (project_id, name)
);

CREATE TABLE public.registry_entities (
    project_id bigint NOT NULL REFERENCES public.projects (id) ON DELETE CASCADE,
    id text NOT NULL CHECK (id COLLATE "C" ~ '^ent_[A-Za-z0-9]+$'),
    name text NOT NULL CHECK (btrim(name) <> ''),
    PRIMARY KEY (project_id, id),
    UNIQUE (project_id, name)
);

CREATE TABLE public.registry_fields (
    project_id bigint NOT NULL,
    id text NOT NULL CHECK (id COLLATE "C" ~ '^fld_[A-Za-z0-9]+$'),
    event_type_id text NOT NULL,
    name text NOT NULL CHECK (btrim(name) <> ''),
    description text,
    field_type text NOT NULL CHECK (field_type IN ('string', 'int', 'float', 'bool', 'timestamp', 'enum', 'json')),
    unit text CHECK (btrim(unit) <> ''),
    semantic text NOT NULL DEFAULT 'unknown' CHECK (
        semantic IN ('unknown', 'money', 'duration', 'count', 'bytes', 'ratio', 'http.status',
                     'http.method', 'url.path', 'error.type', 'error.message', 'email', 'ip',
                     'user_agent', 'geo.country', 'version', 'flag', 'text')
        OR semantic COLLATE "C" ~ '^id\.[^[:space:]]+$'
    ),
    pii_class text NOT NULL DEFAULT 'none' CHECK (
        pii_class IN ('none', 'pseudonymous_id', 'email', 'phone', 'ip', 'name', 'address', 'secret', 'free_text')
    ),
    entity_id text,
    slot text NOT NULL,
    retired_at timestamptz,
    replaces_field_id text CHECK (replaces_field_id <> id),
    PRIMARY KEY (project_id, id),
    UNIQUE (project_id, event_type_id, id),
    FOREIGN KEY (project_id, event_type_id) REFERENCES public.registry_event_types (project_id, id) ON DELETE CASCADE,
    FOREIGN KEY (project_id, entity_id) REFERENCES public.registry_entities (project_id, id),
    FOREIGN KEY (project_id, event_type_id, replaces_field_id)
        REFERENCES public.registry_fields (project_id, event_type_id, id),
    CHECK (slot = 'extra' OR CASE field_type
        WHEN 'string' THEN slot COLLATE "C" ~ '^s(0[1-9]|1[0-9]|2[0-4])$'
            OR (slot IN ('actor', 'account') AND entity_id IS NOT NULL)
        WHEN 'enum' THEN slot COLLATE "C" ~ '^s(0[1-9]|1[0-9]|2[0-4])$'
        WHEN 'int' THEN slot COLLATE "C" ~ '^i(0[1-9]|1[0-2])$'
        WHEN 'float' THEN slot COLLATE "C" ~ '^f(0[1-9]|1[0-2])$'
        WHEN 'bool' THEN slot IN ('b01', 'b02', 'b03', 'b04')
        WHEN 'timestamp' THEN slot IN ('t01', 't02', 't03', 't04')
        ELSE false
    END)
);

CREATE UNIQUE INDEX registry_fields_live_name_idx
    ON public.registry_fields (project_id, event_type_id, name) WHERE retired_at IS NULL;
-- Retirement frees the name for a replacement. The old slot remains reserved for the life of the project.
CREATE UNIQUE INDEX registry_fields_slot_idx
    ON public.registry_fields (project_id, event_type_id, slot) WHERE slot <> 'extra';
CREATE INDEX registry_fields_entity_idx
    ON public.registry_fields (project_id, entity_id) WHERE entity_id IS NOT NULL;

CREATE TABLE public.registry_templates (
    project_id bigint NOT NULL REFERENCES public.projects (id) ON DELETE CASCADE,
    id text NOT NULL CHECK (id COLLATE "C" ~ '^tpl_[A-Za-z0-9]+$'),
    storage_id bigint GENERATED ALWAYS AS IDENTITY UNIQUE CHECK (storage_id > 0),
    event_type_id text,
    status text NOT NULL DEFAULT 'dormant' CHECK (status IN ('dormant', 'provisional', 'active', 'retired')),
    source jsonb NOT NULL CHECK (
        jsonb_typeof(source) = 'object' AND (source ->> 'kind' IN ('callsite', 'sdk_template', 'mined')) IS TRUE
    ),
    match_pattern jsonb NOT NULL CHECK (
        jsonb_typeof(match_pattern) = 'object' AND (match_pattern ->> 'kind' IN ('text', 'object', 'args')) IS TRUE
    ),
    PRIMARY KEY (project_id, id),
    UNIQUE (project_id, id, event_type_id),
    FOREIGN KEY (project_id, event_type_id) REFERENCES public.registry_event_types (project_id, id),
    CHECK ((status = 'dormant') = (event_type_id IS NULL))
);

CREATE INDEX registry_templates_event_type_idx
    ON public.registry_templates (project_id, event_type_id) WHERE event_type_id IS NOT NULL;

CREATE FUNCTION public.registry_keep_template_event_type() RETURNS trigger
    LANGUAGE plpgsql SET search_path = pg_catalog
AS $$
BEGIN
    IF OLD.event_type_id IS NOT NULL AND NEW.event_type_id IS DISTINCT FROM OLD.event_type_id THEN
        RAISE EXCEPTION 'a template can only be attached to an event type once' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER registry_keep_template_event_type
    BEFORE UPDATE OF event_type_id ON public.registry_templates
    FOR EACH ROW EXECUTE FUNCTION public.registry_keep_template_event_type();

CREATE TABLE public.registry_parser_specs (
    project_id bigint NOT NULL,
    template_id text NOT NULL,
    event_type_id text NOT NULL,
    version bigint NOT NULL CHECK (version BETWEEN 1 AND 4294967295),
    spec jsonb NOT NULL CHECK (
        jsonb_typeof(spec) = 'object'
        AND (spec ->> 'origin' IN ('agent', 'user')) IS TRUE
        AND (spec ->> 'status' IN ('provisional', 'active', 'retired')) IS TRUE
        AND jsonb_typeof(spec -> 'match') IS NOT DISTINCT FROM 'object'
        AND jsonb_typeof(spec -> 'fields') IS NOT DISTINCT FROM 'array'
        AND jsonb_typeof(spec -> 'tests') IS NOT DISTINCT FROM 'array'
    ),
    valid_from_commit text GENERATED ALWAYS AS (spec #>> '{source,valid_from_commit}') STORED
        CHECK (btrim(valid_from_commit) <> ''),
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (project_id, template_id, version),
    FOREIGN KEY (project_id, template_id, event_type_id)
        REFERENCES public.registry_templates (project_id, id, event_type_id) ON DELETE CASCADE,
    CHECK (spec @> jsonb_build_object('template', template_id, 'version', version))
);

-- The empty registry is snapshot 1. A loader unit pins a global version from this ledger.
CREATE TABLE public.registry_snapshots (
    version bigint PRIMARY KEY CHECK (version > 0)
);
INSERT INTO public.registry_snapshots (version) VALUES (1);

CREATE TABLE public.registry_snapshot_clock (
    singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
    version bigint NOT NULL REFERENCES public.registry_snapshots (version) DEFERRABLE INITIALLY DEFERRED
);
INSERT INTO public.registry_snapshot_clock (version) VALUES (1);

-- Resolve a pinned version with the newest bundle at or below it for that project.
-- Project deletion removes the bundles and preserves global version identities.
CREATE TABLE public.registry_project_snapshots (
    project_id bigint NOT NULL REFERENCES public.projects (id) ON DELETE CASCADE,
    snapshot_version bigint NOT NULL UNIQUE REFERENCES public.registry_snapshots (version),
    bundle jsonb NOT NULL CHECK (jsonb_typeof(bundle) = 'object'),
    PRIMARY KEY (project_id, snapshot_version)
);

CREATE FUNCTION public.registry_allocate_snapshot() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
BEGIN
    IF NEW.snapshot_version IS NOT NULL THEN
        RAISE EXCEPTION 'snapshot versions are allocated by the registry' USING ERRCODE = '23514';
    END IF;
    -- Taking the clock row lock through commit keeps published versions in commit order.
    UPDATE public.registry_snapshot_clock SET version = version + 1 WHERE singleton
    RETURNING version INTO STRICT NEW.snapshot_version;
    INSERT INTO public.registry_snapshots (version) VALUES (NEW.snapshot_version);
    RETURN NEW;
END;
$$;

CREATE TRIGGER registry_allocate_snapshot
    BEFORE INSERT ON public.registry_project_snapshots
    FOR EACH ROW EXECUTE FUNCTION public.registry_allocate_snapshot();

-- Current membership can include multiple releases of one template.
CREATE TABLE public.registry_live_versions (
    project_id bigint NOT NULL,
    template_id text NOT NULL,
    parser_version bigint NOT NULL,
    published_snapshot_version bigint NOT NULL,
    PRIMARY KEY (project_id, template_id, parser_version),
    FOREIGN KEY (project_id, template_id, parser_version)
        REFERENCES public.registry_parser_specs (project_id, template_id, version) ON DELETE CASCADE,
    FOREIGN KEY (project_id, published_snapshot_version)
        REFERENCES public.registry_project_snapshots (project_id, snapshot_version) ON DELETE CASCADE
);

CREATE INDEX registry_live_versions_snapshot_idx
    ON public.registry_live_versions (project_id, published_snapshot_version);

CREATE TABLE public.registry_shape_clusters (
    project_id bigint NOT NULL REFERENCES public.projects (id) ON DELETE CASCADE,
    service text NOT NULL CHECK (btrim(service) <> ''),
    signature text NOT NULL CHECK (btrim(signature) <> ''),
    pattern jsonb NOT NULL CHECK (jsonb_typeof(pattern) = 'object'),
    record_count bigint NOT NULL DEFAULT 1 CHECK (record_count > 0),
    first_seen_at timestamptz NOT NULL DEFAULT statement_timestamp(),
    last_seen_at timestamptz NOT NULL DEFAULT statement_timestamp() CHECK (last_seen_at >= first_seen_at),
    samples jsonb NOT NULL DEFAULT '[]'::jsonb CHECK (CASE WHEN jsonb_typeof(samples) = 'array'
        THEN jsonb_array_length(samples) <= least(record_count, 20) ELSE false END),
    template_id text,
    PRIMARY KEY (project_id, service, signature),
    FOREIGN KEY (project_id, template_id) REFERENCES public.registry_templates (project_id, id)
);

CREATE INDEX registry_shape_clusters_unresolved_idx
    ON public.registry_shape_clusters (project_id, first_seen_at) WHERE template_id IS NULL;

ALTER TABLE public.registry_event_types ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.registry_event_types FORCE ROW LEVEL SECURITY;
CREATE POLICY registry_event_types_scope ON public.registry_event_types
    USING (project_id = nullif(current_setting('bind.project_id', true), '')::bigint);

ALTER TABLE public.registry_entities ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.registry_entities FORCE ROW LEVEL SECURITY;
CREATE POLICY registry_entities_scope ON public.registry_entities
    USING (project_id = nullif(current_setting('bind.project_id', true), '')::bigint);

ALTER TABLE public.registry_fields ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.registry_fields FORCE ROW LEVEL SECURITY;
CREATE POLICY registry_fields_scope ON public.registry_fields
    USING (project_id = nullif(current_setting('bind.project_id', true), '')::bigint);

ALTER TABLE public.registry_templates ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.registry_templates FORCE ROW LEVEL SECURITY;
CREATE POLICY registry_templates_scope ON public.registry_templates
    USING (project_id = nullif(current_setting('bind.project_id', true), '')::bigint);

ALTER TABLE public.registry_parser_specs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.registry_parser_specs FORCE ROW LEVEL SECURITY;
CREATE POLICY registry_parser_specs_scope ON public.registry_parser_specs
    USING (project_id = nullif(current_setting('bind.project_id', true), '')::bigint);

ALTER TABLE public.registry_project_snapshots ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.registry_project_snapshots FORCE ROW LEVEL SECURITY;
CREATE POLICY registry_project_snapshots_scope ON public.registry_project_snapshots
    USING (project_id = nullif(current_setting('bind.project_id', true), '')::bigint);

ALTER TABLE public.registry_live_versions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.registry_live_versions FORCE ROW LEVEL SECURITY;
CREATE POLICY registry_live_versions_scope ON public.registry_live_versions
    USING (project_id = nullif(current_setting('bind.project_id', true), '')::bigint);

ALTER TABLE public.registry_shape_clusters ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.registry_shape_clusters FORCE ROW LEVEL SECURITY;
CREATE POLICY registry_shape_clusters_scope ON public.registry_shape_clusters
    USING (project_id = nullif(current_setting('bind.project_id', true), '')::bigint);

REVOKE EXECUTE ON FUNCTION public.registry_keep_template_event_type(), public.registry_allocate_snapshot()
    FROM PUBLIC;

DO $$
DECLARE
    role_name text;
BEGIN
    FOREACH role_name IN ARRAY ARRAY['bind_api', 'bind_worker', 'bind_loader'] LOOP
        IF EXISTS (SELECT FROM pg_roles WHERE rolname = role_name) THEN
            EXECUTE format('GRANT SELECT ON public.registry_snapshot_clock, public.registry_snapshots,
                public.registry_event_types, public.registry_entities, public.registry_fields,
                public.registry_templates, public.registry_parser_specs, public.registry_project_snapshots,
                public.registry_live_versions, public.registry_shape_clusters TO %I', role_name);
        END IF;
    END LOOP;

    -- Runtime roles have no destructive grants on history. Project deletion removes it by cascade.
    FOREACH role_name IN ARRAY ARRAY['bind_api', 'bind_worker'] LOOP
        IF EXISTS (SELECT FROM pg_roles WHERE rolname = role_name) THEN
            EXECUTE format('GRANT INSERT ON public.registry_event_types, public.registry_entities,
                public.registry_fields, public.registry_templates, public.registry_parser_specs,
                public.registry_live_versions TO %I', role_name);
            EXECUTE format('GRANT UPDATE (name, description, schema_version) ON public.registry_event_types TO %I', role_name);
            EXECUTE format('GRANT UPDATE (name) ON public.registry_entities TO %I', role_name);
            EXECUTE format('GRANT UPDATE (name, description, semantic, pii_class, retired_at)
                ON public.registry_fields TO %I', role_name);
            EXECUTE format('GRANT UPDATE (status, event_type_id) ON public.registry_templates TO %I', role_name);
            EXECUTE format('GRANT INSERT (project_id, bundle) ON public.registry_project_snapshots TO %I', role_name);
            EXECUTE format('GRANT DELETE ON public.registry_live_versions TO %I', role_name);
        END IF;
    END LOOP;

    FOREACH role_name IN ARRAY ARRAY['bind_loader', 'bind_worker'] LOOP
        IF EXISTS (SELECT FROM pg_roles WHERE rolname = role_name) THEN
            EXECUTE format('GRANT INSERT, UPDATE (pattern, record_count, last_seen_at, samples, template_id)
                ON public.registry_shape_clusters TO %I', role_name);
        END IF;
    END LOOP;
END;
$$;
