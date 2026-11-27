DROP TRIGGER event_require_fill_completion ON public.event_generations;
DROP FUNCTION public.event_require_fill_completion();
DROP FUNCTION public.event_reset_fill_chunks(bigint, bigint);
DROP FUNCTION public.event_complete_fill_chunk(bigint, bigint, date, uuid, jsonb);
DROP FUNCTION public.event_drain_fill_chunk(bigint, bigint, date, uuid, text);
DROP FUNCTION public.event_begin_fill_chunk(bigint, bigint, date, uuid, text);
DROP FUNCTION public.event_open_fill(bigint, text, bigint, bigint, uuid, public.event_rec_seq, jsonb, jsonb);
DROP TABLE public.event_fill_attempts, public.event_fill_chunks, public.event_fill_generations;
