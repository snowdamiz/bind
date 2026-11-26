CREATE FUNCTION public.registry_assign_field_slot(
    p_project_id bigint,
    p_event_type_id text,
    p_field_id text,
    p_name text,
    p_field_type text,
    p_unit text DEFAULT NULL,
    p_semantic text DEFAULT 'unknown',
    p_pii_class text DEFAULT 'none',
    p_entity_id text DEFAULT NULL,
    p_entity_slot text DEFAULT NULL,
    p_replaces_field_id text DEFAULT NULL,
    p_description text DEFAULT NULL
) RETURNS TABLE (slot text, overflow boolean, created boolean)
LANGUAGE plpgsql SECURITY INVOKER SET search_path = pg_catalog AS $$
DECLARE
    current_field public.registry_fields%ROWTYPE;
    family_prefix text;
    family_size integer;
    chosen_slot text;
BEGIN
    IF p_project_id IS NULL OR p_project_id NOT BETWEEN 1 AND 4294967295
       OR nullif(current_setting('bind.project_id', true), '')::bigint IS DISTINCT FROM p_project_id THEN
        RAISE EXCEPTION 'registry field assignment requires the scoped project' USING ERRCODE = '42501';
    END IF;

    CASE p_field_type
        WHEN 'string', 'enum' THEN family_prefix := 's'; family_size := 24;
        WHEN 'int' THEN family_prefix := 'i'; family_size := 12;
        WHEN 'float' THEN family_prefix := 'f'; family_size := 12;
        WHEN 'bool' THEN family_prefix := 'b'; family_size := 4;
        WHEN 'timestamp' THEN family_prefix := 't'; family_size := 4;
        WHEN 'json' THEN family_prefix := ''; family_size := 0;
        ELSE RAISE EXCEPTION 'unknown registry field type' USING ERRCODE = '22023';
    END CASE;

    IF p_entity_slot IS NOT NULL AND (
        p_entity_slot NOT IN ('actor', 'account') OR p_entity_id IS NULL OR p_field_type <> 'string'
    ) THEN
        RAISE EXCEPTION 'entity slots require a classified string entity field' USING ERRCODE = '22023';
    END IF;

    -- The event row serializes allocations, including the choice of a free slot.
    PERFORM 1 FROM public.registry_event_types AS e
        WHERE e.project_id = p_project_id AND e.id = p_event_type_id
        FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'registry event type does not exist in this project' USING ERRCODE = '23503';
    END IF;

    SELECT f.* INTO current_field FROM public.registry_fields AS f
        WHERE f.project_id = p_project_id AND f.id = p_field_id;
    IF FOUND THEN
        IF (current_field.event_type_id, current_field.field_type, current_field.unit,
            current_field.entity_id, current_field.replaces_field_id)
            IS DISTINCT FROM
           (p_event_type_id, p_field_type, p_unit, p_entity_id, p_replaces_field_id) THEN
            RAISE EXCEPTION 'field ID already has a different storage identity' USING ERRCODE = '23505';
        END IF;
        RETURN QUERY SELECT current_field.slot, current_field.slot = 'extra', false;
        RETURN;
    END IF;

    SELECT candidate.name INTO chosen_slot
    FROM (
        SELECT p_entity_slot AS name, 0 AS priority WHERE p_entity_slot IS NOT NULL
        UNION ALL
        SELECT family_prefix || lpad(n::text, 2, '0'), n FROM generate_series(1, family_size) AS n
    ) AS candidate
    WHERE NOT EXISTS (
        SELECT 1 FROM public.registry_fields AS f
        WHERE f.project_id = p_project_id AND f.event_type_id = p_event_type_id AND f.slot = candidate.name
    )
    ORDER BY candidate.priority
    LIMIT 1;
    chosen_slot := coalesce(chosen_slot, 'extra');

    INSERT INTO public.registry_fields (
        project_id, id, event_type_id, name, description, field_type, unit,
        semantic, pii_class, entity_id, slot, replaces_field_id
    ) VALUES (
        p_project_id, p_field_id, p_event_type_id, p_name, p_description, p_field_type, p_unit,
        p_semantic, p_pii_class, p_entity_id, chosen_slot, p_replaces_field_id
    );
    RETURN QUERY SELECT chosen_slot, chosen_slot = 'extra', true;
END;
$$;

REVOKE EXECUTE ON FUNCTION public.registry_assign_field_slot(
    bigint, text, text, text, text, text, text, text, text, text, text, text
) FROM PUBLIC;

DO $$
DECLARE
    role_name text;
BEGIN
    FOREACH role_name IN ARRAY ARRAY['bind_api', 'bind_worker'] LOOP
        IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = role_name) THEN
            EXECUTE format('GRANT EXECUTE ON FUNCTION public.registry_assign_field_slot(
                bigint, text, text, text, text, text, text, text, text, text, text, text
            ) TO %I', role_name);
        END IF;
    END LOOP;
END;
$$;
