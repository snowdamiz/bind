-- A rollback would discard the restore barrier and the quarantine/retirement
-- audit once the feature has been used. Only remove an untouched installation.
LOCK TABLE public.loader_retirement_control, public.loader_slot_retirements,
    public.loader_quarantine_receipts IN ACCESS EXCLUSIVE MODE;
DO $$
BEGIN
    IF EXISTS (SELECT FROM public.loader_retirement_control WHERE store_id IS NOT NULL OR restore_id IS NOT NULL)
        OR EXISTS (SELECT FROM public.loader_slot_retirements)
        OR EXISTS (SELECT FROM public.loader_quarantine_receipts) THEN
        RAISE EXCEPTION 'cannot discard active retirement or quarantine metadata' USING ERRCODE = '55000';
    END IF;
END;
$$;

DROP FUNCTION public.loader_record_quarantine(text, integer, bigint, text, bigint, text, text, bigint, text, integer, text, text, text, text);
DROP FUNCTION public.loader_resume_retirement(text);
DROP FUNCTION public.loader_resolve_retirement(text, bigint, text, boolean, text);
DROP FUNCTION public.loader_pause_retirement(text, bigint);
DROP FUNCTION public.loader_complete_retirement(bigint, text);
DROP FUNCTION public.loader_admit_retirement(text, integer, bigint, text, bigint, text, text, bigint, bigint,
    text, text, text, text, text);
DROP FUNCTION public.loader_retirement_candidates(text, integer, bigint, text, bigint, integer);
DROP FUNCTION public.loader_retirement_require_durable();
DROP TABLE public.loader_quarantine_receipts, public.loader_slot_retirements, public.loader_retirement_control;
