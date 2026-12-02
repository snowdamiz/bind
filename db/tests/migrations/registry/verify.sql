CREATE FUNCTION pg_temp.require(ok boolean, description text) RETURNS void
    LANGUAGE plpgsql AS $$
BEGIN
    IF ok IS DISTINCT FROM true THEN
        RAISE EXCEPTION 'check failed: %', description;
    END IF;
END;
$$;

CREATE FUNCTION pg_temp.expect_error(command text, expected_state text) RETURNS void
    LANGUAGE plpgsql AS $$
BEGIN
    EXECUTE command;
    RAISE EXCEPTION 'expected SQLSTATE % from %', expected_state, command;
EXCEPTION WHEN OTHERS THEN
    IF SQLSTATE <> expected_state THEN
        RAISE;
    END IF;
END;
$$;

CREATE FUNCTION pg_temp.spec(template_id text, version bigint, release_commit text DEFAULT NULL) RETURNS jsonb
    LANGUAGE sql AS $$
    SELECT jsonb_build_object(
        'template', template_id, 'version', version, 'event', 'order.paid', 'spec_version', 1,
        'status', 'active', 'origin', 'agent', 'fields', '[]'::jsonb, 'tests', '[]'::jsonb,
        'match', '{"kind":"text","segments":[{"lit":"paid"}]}'::jsonb,
        'source', jsonb_strip_nulls(jsonb_build_object('kind', 'mined', 'valid_from_commit', release_commit))
    );
$$;

SET LOCAL ROLE bind_api;
SET LOCAL bind.project_id = '1';
INSERT INTO registry_event_types (project_id, id, name) VALUES
    (1, 'evt_Order', 'order.paid'), (1, 'evt_Return', 'order.returned');
INSERT INTO registry_entities (project_id, id, name) VALUES (1, 'ent_User', 'user');
INSERT INTO registry_fields (project_id, id, event_type_id, name, field_type, entity_id, slot) VALUES
    (1, 'fld_Actor', 'evt_Order', 'user_id', 'string', 'ent_User', 'actor'),
    (1, 'fld_Buyer', 'evt_Return', 'buyer_id', 'string', 'ent_User', 'actor'),
    (1, 'fld_Amount', 'evt_Order', 'amount', 'int', NULL, 'i01'),
    (1, 'fld_Extra', 'evt_Order', 'metadata', 'json', NULL, 'extra'),
    (1, 'fld_Overflow', 'evt_Order', 'overflow', 'float', NULL, 'extra');
SELECT pg_temp.expect_error($sql$
    INSERT INTO registry_event_types (project_id, id, name) VALUES (1, 'evt_Duplicate', 'order.paid')
$sql$, '23505');
SELECT pg_temp.expect_error($sql$
    INSERT INTO registry_fields (project_id, id, event_type_id, name, field_type, slot)
    VALUES (1, 'fld_Duplicate', 'evt_Order', 'amount', 'int', 'i02')
$sql$, '23505');
SELECT pg_temp.expect_error($sql$
    INSERT INTO registry_fields (project_id, id, event_type_id, name, field_type, slot)
    VALUES (1, 'fld_WrongSlot', 'evt_Order', 'wrong_slot', 'int', 'f01')
$sql$, '23514');
SELECT pg_temp.expect_error($sql$
    INSERT INTO registry_fields (project_id, id, event_type_id, name, field_type, slot)
    VALUES (1, 'fld_PastLimit', 'evt_Order', 'past_limit', 'string', 's25')
$sql$, '23514');

INSERT INTO registry_templates (project_id, id, source, match_pattern) VALUES
    (1, 'tpl_Dormant', '{"kind":"callsite"}', '{"kind":"text","segments":[{"lit":"paid"}]}');
SELECT pg_temp.expect_error($sql$
    INSERT INTO registry_parser_specs (project_id, template_id, event_type_id, version, spec)
    VALUES (1, 'tpl_Dormant', 'evt_Order', 1, pg_temp.spec('tpl_Dormant', 1))
$sql$, '23503');
UPDATE registry_templates SET event_type_id = 'evt_Order', status = 'provisional' WHERE id = 'tpl_Dormant';
UPDATE registry_templates SET status = 'active' WHERE id = 'tpl_Dormant';
SELECT pg_temp.expect_error($sql$
    UPDATE registry_templates SET event_type_id = 'evt_Return' WHERE id = 'tpl_Dormant'
$sql$, '23514');
SELECT pg_temp.expect_error($sql$
    UPDATE registry_templates SET match_pattern = '{"kind":"object"}' WHERE id = 'tpl_Dormant'
$sql$, '42501');
SELECT pg_temp.expect_error($sql$
    UPDATE registry_templates SET source = '{"kind":"mined"}' WHERE id = 'tpl_Dormant'
$sql$, '42501');

INSERT INTO registry_templates (project_id, id, event_type_id, status, source, match_pattern) VALUES
    (1, 'tpl_Also', 'evt_Order', 'active', '{"kind":"sdk_template"}', '{"kind":"args","strings":["paid"]}');
INSERT INTO registry_parser_specs (project_id, template_id, event_type_id, version, spec) VALUES
    (1, 'tpl_Dormant', 'evt_Order', 1, pg_temp.spec('tpl_Dormant', 1)),
    (1, 'tpl_Dormant', 'evt_Order', 2, pg_temp.spec('tpl_Dormant', 2, '9f3c2ab')),
    (1, 'tpl_Also', 'evt_Order', 1, pg_temp.spec('tpl_Also', 1) || '{"match":{"kind":"args","strings":["paid"]}}');
SELECT pg_temp.expect_error($sql$
    INSERT INTO registry_parser_specs (project_id, template_id, event_type_id, version, spec)
    VALUES (1, 'tpl_Dormant', 'evt_Order', 1, pg_temp.spec('tpl_Dormant', 1))
$sql$, '23505');
SELECT pg_temp.expect_error($sql$
    INSERT INTO registry_parser_specs (project_id, template_id, event_type_id, version, spec)
    VALUES (1, 'tpl_Dormant', 'evt_Order', 3, pg_temp.spec('tpl_Dormant', 2))
$sql$, '23514');
SELECT pg_temp.expect_error($sql$
    INSERT INTO registry_parser_specs (project_id, template_id, event_type_id, version, spec)
    VALUES (1, 'tpl_Dormant', 'evt_Order', 4294967296, pg_temp.spec('tpl_Dormant', 4294967296))
$sql$, '23514');
SELECT pg_temp.expect_error($sql$
    UPDATE registry_parser_specs SET spec = pg_temp.spec('tpl_Dormant', 1) WHERE version = 1
$sql$, '42501');
SELECT pg_temp.expect_error($sql$
    DELETE FROM registry_parser_specs WHERE template_id = 'tpl_Dormant' AND version = 2
$sql$, '42501');

WITH snapshot AS (
    INSERT INTO registry_project_snapshots (project_id, bundle)
        VALUES (1, '{"field":"amount","versions":[1,2]}') RETURNING snapshot_version
)
INSERT INTO registry_live_versions (project_id, template_id, parser_version, published_snapshot_version)
SELECT project_id, template_id, version, snapshot_version FROM registry_parser_specs CROSS JOIN snapshot;
SELECT pg_temp.require((SELECT count(*) FROM registry_live_versions) = 3, 'two templates and two live versions');
SELECT pg_temp.require((SELECT valid_from_commit FROM registry_parser_specs
    WHERE template_id = 'tpl_Dormant' AND version = 2) = '9f3c2ab', 'release commit stored with immutable spec');

SET LOCAL ROLE bind_worker;
SET LOCAL bind.project_id = '2';
INSERT INTO registry_event_types (project_id, id, name) VALUES
    (2, 'evt_Order', 'order.paid'), (2, 'evt_OnlyTwo', 'foreign.event');
INSERT INTO registry_entities (project_id, id, name) VALUES
    (2, 'ent_User', 'user'), (2, 'ent_OnlyTwo', 'foreign');
INSERT INTO registry_fields (project_id, id, event_type_id, name, field_type, slot)
VALUES (2, 'fld_Amount', 'evt_Order', 'amount', 'int', 'i01');
INSERT INTO registry_templates (project_id, id, event_type_id, status, source, match_pattern) VALUES
    (2, 'tpl_OnlyTwo', 'evt_Order', 'active', '{"kind":"mined"}', '{"kind":"text","segments":[{"lit":"paid"}]}');
INSERT INTO registry_parser_specs (project_id, template_id, event_type_id, version, spec)
VALUES (2, 'tpl_OnlyTwo', 'evt_Order', 1, pg_temp.spec('tpl_OnlyTwo', 1));
WITH snapshot AS (
    INSERT INTO registry_project_snapshots (project_id, bundle) VALUES (2, '{"field":"foreign"}')
        RETURNING snapshot_version
)
INSERT INTO registry_live_versions VALUES (2, 'tpl_OnlyTwo', 1, (SELECT snapshot_version FROM snapshot));
INSERT INTO registry_shape_clusters (project_id, service, signature, pattern)
VALUES (2, 'shop', 'same-signature', '{"tokens":["paid"]}');

SET LOCAL bind.project_id = '1';
SELECT pg_temp.expect_error($sql$
    INSERT INTO registry_templates (project_id, id, event_type_id, status, source, match_pattern)
    VALUES (1, 'tpl_BadEvent', 'evt_OnlyTwo', 'active', '{"kind":"mined"}', '{"kind":"text"}')
$sql$, '23503');
SELECT pg_temp.expect_error($sql$
    INSERT INTO registry_fields (project_id, id, event_type_id, name, field_type, entity_id, slot)
    VALUES (1, 'fld_BadEntity', 'evt_Order', 'foreign', 'string', 'ent_OnlyTwo', 'extra')
$sql$, '23503');
SELECT pg_temp.expect_error($sql$
    INSERT INTO registry_parser_specs (project_id, template_id, event_type_id, version, spec)
    VALUES (1, 'tpl_OnlyTwo', 'evt_Order', 1, pg_temp.spec('tpl_OnlyTwo', 1))
$sql$, '23503');
SELECT pg_temp.expect_error($sql$
    INSERT INTO registry_parser_specs (project_id, template_id, event_type_id, version, spec)
    VALUES (1, 'tpl_Dormant', 'evt_Return', 3, pg_temp.spec('tpl_Dormant', 3))
$sql$, '23503');

UPDATE registry_fields SET name = 'amount_cents' WHERE id = 'fld_Amount';
UPDATE registry_fields SET retired_at = statement_timestamp() WHERE id = 'fld_Amount';
SELECT pg_temp.expect_error($sql$
    INSERT INTO registry_fields (project_id, id, event_type_id, name, field_type, slot)
    VALUES (1, 'fld_Reused', 'evt_Order', 'reused', 'int', 'i01')
$sql$, '23505');
SELECT pg_temp.expect_error($sql$
    DELETE FROM registry_fields WHERE id = 'fld_Amount'
$sql$, '42501');
SELECT pg_temp.expect_error($sql$
    UPDATE registry_fields SET slot = 'i02' WHERE id = 'fld_Amount'
$sql$, '42501');
SELECT pg_temp.expect_error($sql$
    UPDATE registry_fields SET field_type = 'float' WHERE id = 'fld_Amount'
$sql$, '42501');
SELECT pg_temp.expect_error($sql$
    UPDATE registry_fields SET unit = 'USD' WHERE id = 'fld_Amount'
$sql$, '42501');
SELECT pg_temp.expect_error($sql$
    UPDATE registry_fields SET entity_id = 'ent_User' WHERE id = 'fld_Amount'
$sql$, '42501');
INSERT INTO registry_fields (project_id, id, event_type_id, name, field_type, slot, unit, replaces_field_id)
VALUES (1, 'fld_Revised', 'evt_Order', 'amount_cents', 'float', 'f01', 'USD', 'fld_Amount');
SELECT pg_temp.require((
    SELECT name = 'amount_cents' AND field_type = 'int' AND slot = 'i01' AND retired_at IS NOT NULL
    FROM registry_fields WHERE id = 'fld_Amount'
), 'replacement preserves the renamed predecessor and its storage identity');
SELECT pg_temp.expect_error($sql$
    INSERT INTO registry_fields (project_id, id, event_type_id, name, field_type, slot, replaces_field_id)
    VALUES (1, 'fld_WrongReplacement', 'evt_Return', 'amount', 'int', 'i01', 'fld_Amount')
$sql$, '23503');

-- Fields for overlapping releases may both stay live. The predecessor can
-- have an alias without changing its identity, type, unit, or reserved slot.
INSERT INTO registry_fields (project_id, id, event_type_id, name, field_type, slot, unit)
VALUES (1, 'fld_OldDuration', 'evt_Order', 'duration', 'int', 'i02', 'ms');
UPDATE registry_fields SET name = 'legacy_duration' WHERE id = 'fld_OldDuration';
INSERT INTO registry_fields (project_id, id, event_type_id, name, field_type, slot, unit, replaces_field_id)
VALUES (1, 'fld_NewDuration', 'evt_Order', 'duration', 'int', 'i03', 's', 'fld_OldDuration');
SELECT pg_temp.require((
    SELECT count(*) = 2 FROM registry_fields
    WHERE id IN ('fld_OldDuration', 'fld_NewDuration') AND retired_at IS NULL
), 'linked old and new fields can coexist without retiring either');

INSERT INTO registry_parser_specs (project_id, template_id, event_type_id, version, spec)
SELECT project_id, template_id, event_type_id, 3, spec || '{"version":3}'
FROM registry_parser_specs WHERE template_id = 'tpl_Dormant' AND version = 1;
SELECT pg_temp.expect_error($sql$
    INSERT INTO registry_live_versions VALUES (1, 'tpl_Dormant', 3, 3)
$sql$, '23503');
SELECT pg_temp.expect_error($sql$
    INSERT INTO registry_project_snapshots (project_id, bundle) VALUES (2, '{"forged":true}')
$sql$, '42501');
SELECT pg_temp.expect_error($sql$
    INSERT INTO registry_project_snapshots (project_id, snapshot_version, bundle) VALUES (1, 1, '{}')
$sql$, '42501');
WITH snapshot AS (
    INSERT INTO registry_project_snapshots (project_id, bundle)
        VALUES (1, '{"field":"amount_cents","versions":[2,3]}') RETURNING snapshot_version
)
INSERT INTO registry_live_versions VALUES (1, 'tpl_Dormant', 3, (SELECT snapshot_version FROM snapshot));
DELETE FROM registry_live_versions WHERE template_id = 'tpl_Dormant' AND parser_version = 1;
SELECT pg_temp.require((SELECT version FROM registry_snapshot_clock) = 4, 'rejected publication leaves no gap');
SELECT pg_temp.require((SELECT version FROM registry_snapshots ORDER BY version DESC LIMIT 1) = 4,
    'registry-wide publication ledger includes project two');
SELECT pg_temp.require((
    SELECT bundle ->> 'field' FROM registry_project_snapshots WHERE snapshot_version <= 3
    ORDER BY snapshot_version DESC LIMIT 1
) = 'amount', 'pinned snapshot resolves the older project bundle across a foreign publication');
SELECT pg_temp.require((
    SELECT bundle ->> 'field' FROM registry_project_snapshots WHERE snapshot_version <= 4
    ORDER BY snapshot_version DESC LIMIT 1
) = 'amount_cents', 'latest global publication resolves the new project bundle');
SELECT pg_temp.require((SELECT count(*) FROM registry_parser_specs) = 4, 'an old unpublished spec still exists');
SELECT pg_temp.expect_error($sql$
    UPDATE registry_project_snapshots SET bundle = '{}' WHERE snapshot_version = 2
$sql$, '42501');
SELECT pg_temp.expect_error($sql$
    DELETE FROM registry_project_snapshots WHERE snapshot_version = 2
$sql$, '42501');
SELECT pg_temp.expect_error($sql$
    UPDATE registry_snapshot_clock SET version = 2
$sql$, '42501');

SET LOCAL ROLE bind_loader;
INSERT INTO registry_shape_clusters (project_id, service, signature, pattern, samples)
VALUES (1, 'shop', 'same-signature', '{"tokens":["paid"]}', '["paid"]');
UPDATE registry_shape_clusters
SET record_count = record_count + 4, last_seen_at = statement_timestamp(), samples = '["paid","paid"]'
WHERE service = 'shop' AND signature = 'same-signature';
SELECT pg_temp.require((SELECT record_count FROM registry_shape_clusters) = 5, 'cluster count updates in project scope');
SELECT pg_temp.expect_error($sql$
    UPDATE registry_shape_clusters SET template_id = 'tpl_OnlyTwo' WHERE service = 'shop'
$sql$, '23503');
SELECT pg_temp.expect_error($sql$
    UPDATE registry_shape_clusters SET samples = '["1","2","3","4","5","6"]' WHERE service = 'shop'
$sql$, '23514');
SELECT pg_temp.expect_error($sql$
    UPDATE registry_shape_clusters
    SET record_count = 21, samples = (SELECT jsonb_agg(i) FROM generate_series(1, 21) AS i)
$sql$, '23514');
SELECT pg_temp.expect_error($sql$
    INSERT INTO registry_project_snapshots (project_id, bundle) VALUES (1, '{}')
$sql$, '42501');
UPDATE registry_shape_clusters SET template_id = 'tpl_Dormant' WHERE service = 'shop';

-- Check each tenant table with a non-owner service role, plus the forced policy on its owner.
DO $$
DECLARE
    table_name text;
    visible boolean;
BEGIN
    FOR table_name IN SELECT c.relname FROM pg_class c
        WHERE c.relnamespace = 'public'::regnamespace AND c.relkind = 'r' AND c.relrowsecurity
            AND left(c.relname, 9) = 'registry_'
    LOOP
        EXECUTE format('SELECT count(*) > 0 AND bool_and(project_id = 1) FROM public.%I', table_name) INTO visible;
        PERFORM pg_temp.require(visible, table_name || ' isolates project one');
    END LOOP;
END;
$$;
SET LOCAL bind.project_id = '';
SET LOCAL ROLE bind_migrator;
DO $$
DECLARE
    table_name text;
    table_count integer := 0;
    visible boolean;
BEGIN
    FOR table_name IN SELECT c.relname FROM pg_class c
        WHERE c.relnamespace = 'public'::regnamespace AND c.relkind = 'r' AND c.relforcerowsecurity
            AND left(c.relname, 9) = 'registry_'
    LOOP
        EXECUTE format('SELECT EXISTS (SELECT FROM public.%I)', table_name) INTO visible;
        PERFORM pg_temp.require(NOT visible, table_name || ' hides rows from unscoped owner');
        table_count := table_count + 1;
    END LOOP;
    PERFORM pg_temp.require(table_count = 8, 'forced RLS on every project table');
END;
$$;
SET LOCAL ROLE bind_api;
SELECT pg_temp.expect_error($sql$
    INSERT INTO registry_event_types (project_id, id, name) VALUES (2, 'evt_NoScope', 'unscoped')
$sql$, '42501');
SET LOCAL ROLE bind_gateway;
SELECT pg_temp.expect_error('SELECT FROM registry_parser_specs', '42501');
SET LOCAL ROLE bind_worker_sandbox;
SELECT pg_temp.expect_error('SELECT FROM registry_shape_clusters', '42501');

-- Check schema-level project deletion, not authorization for the future
-- deletion service. Keep the fixture rows for the registry rollback test.
RESET ROLE;
SAVEPOINT project_cascade;
DELETE FROM projects WHERE id = 1;
DO $$
DECLARE
    table_name text;
    isolated boolean;
BEGIN
    FOR table_name IN SELECT c.relname FROM pg_class c
        WHERE c.relnamespace = 'public'::regnamespace AND c.relkind = 'r' AND c.relforcerowsecurity
            AND left(c.relname, 9) = 'registry_'
    LOOP
        EXECUTE format('SELECT count(*) > 0 AND bool_and(project_id = 2) FROM public.%I', table_name)
            INTO isolated;
        PERFORM pg_temp.require(isolated, table_name || ' cascades only the deleted project');
    END LOOP;
END;
$$;
SELECT pg_temp.require((SELECT count(*) FROM registry_snapshots) = 4, 'global snapshot identities survive project deletion');
SELECT pg_temp.require((SELECT version FROM registry_snapshot_clock) = 4, 'global clock survives project deletion');
ROLLBACK TO SAVEPOINT project_cascade;
RELEASE SAVEPOINT project_cascade;
