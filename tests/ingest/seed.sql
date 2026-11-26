CREATE ROLE bind_gateway LOGIN NOSUPERUSER NOBYPASSRLS;
GRANT SELECT (key_id, key_hash, project_id, env, service) ON public.ingest_keys TO bind_gateway;

INSERT INTO public.organizations (id, slug, name)
    VALUES ('00000000-0000-0000-0000-000000000001', 'fixture', 'Fixture');
INSERT INTO public.projects (org_id, slug, name) VALUES
    ('00000000-0000-0000-0000-000000000001', 'a', 'Project A'),
    ('00000000-0000-0000-0000-000000000001', 'b', 'Project B');
INSERT INTO public.environments (project_id, name) VALUES (2, 'production');
INSERT INTO public.ingest_keys (key_id, key_hash, project_id, key_type, slot, env, service)
    VALUES ('server01', sha256('bsk_server01_fixtureServerIngestSecret000000'::bytea),
                1, 'server', 1, NULL, NULL),
           ('public01', sha256('bpk_public01_fixturePublicIngestSecret000000'::bytea),
                2, 'public', 1, 'production', 'mobile');
