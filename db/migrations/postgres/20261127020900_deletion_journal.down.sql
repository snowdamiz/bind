DO $$
BEGIN
    IF EXISTS (SELECT FROM public.deletion_requests) THEN
        RAISE EXCEPTION 'cannot roll back live deletion authority' USING ERRCODE = '55000';
    END IF;
END;
$$;

DROP TRIGGER deletion_initialize_project ON public.projects;
DROP FUNCTION public.deletion_initialize_project();
DROP FUNCTION public.deletion_append_request(bigint, uuid, jsonb, public.event_rec_seq[]);
DROP FUNCTION public.deletion_read_snapshot(bigint);
DROP TABLE public.deletion_request_records, public.deletion_requests, public.deletion_project_epochs;
