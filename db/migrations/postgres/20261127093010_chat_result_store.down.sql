DROP FUNCTION public.chat_result_purge_expired(integer);
DROP FUNCTION public.chat_result_lock_membership(bigint, uuid);
DROP TABLE public.chat_result_payloads;
DROP TABLE public.chat_result_calls;
DROP TABLE public.chat_result_turns;
ALTER TABLE public.chat_threads DROP COLUMN result_count;
