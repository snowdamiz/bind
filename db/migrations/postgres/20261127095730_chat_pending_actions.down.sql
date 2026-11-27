DROP FUNCTION public.chat_action_publish_alert(bigint, text, jsonb, jsonb, uuid, bigint, bigint);
DROP FUNCTION public.chat_action_purge_expired(integer);
DROP FUNCTION public.chat_action_lock_ask(bigint, uuid, uuid, uuid);
DROP TABLE public.chat_pending_actions;
