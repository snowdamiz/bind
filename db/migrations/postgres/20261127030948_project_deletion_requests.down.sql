DO $$
BEGIN
    IF EXISTS (SELECT FROM public.deletion_requests WHERE kind = 'project')
        OR EXISTS (SELECT FROM public.loader_raw_project_states WHERE deleted)
    THEN
        RAISE EXCEPTION 'retain the gateway deletion gate while project tombstones exist' USING ERRCODE = '55000';
    END IF;
END;
$$;

DROP POLICY ingest_keys_gateway_deletion_gate ON public.ingest_keys;
DROP FUNCTION public.gateway_accepts_project_keys(bigint);
DROP FUNCTION public.deletion_submit_project(bigint, uuid, bigint, text, inet, text);
