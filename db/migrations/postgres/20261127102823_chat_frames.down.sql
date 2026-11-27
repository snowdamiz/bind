LOCK TABLE public.chat_threads, public.chat_messages IN ACCESS EXCLUSIVE MODE;
ALTER TABLE public.chat_threads NO FORCE ROW LEVEL SECURITY;
DO $$
BEGIN
    IF EXISTS (SELECT FROM public.chat_frame_turns) OR
        EXISTS (SELECT FROM public.chat_threads WHERE frame_head <> message_count::bigint * 2) THEN
        RAISE EXCEPTION 'active chat frames require the v1 cursor reader' USING ERRCODE = '55000';
    END IF;
END
$$;

DROP FUNCTION public.chat_frames_purge(integer);
DROP FUNCTION public.chat_frames_replay(bigint, uuid, uuid, bigint, bigint);
DROP FUNCTION public.chat_frames_ask_receipt(bigint, uuid, uuid, uuid, bigint);
DROP FUNCTION public.chat_frames_wire(public.chat_frames, text, bigint, boolean);
DROP FUNCTION public.chat_frames_publish(bigint, uuid, uuid, uuid, uuid, bigint, text, jsonb, bigint);
DROP FUNCTION public.chat_frames_content_valid(jsonb);
DROP FUNCTION public.chat_frames_claim(bigint, uuid, uuid, uuid, uuid);
DROP FUNCTION public.chat_frames_lock_ask(bigint, uuid, uuid, uuid);
DROP FUNCTION public.chat_frames_close_stale(public.chat_frame_turns, bigint);
DROP FUNCTION public.chat_frames_finish(public.chat_frame_turns, jsonb, jsonb, bytea, bigint);
DROP FUNCTION public.chat_frames_prepare_ask(bigint, uuid, boolean);
DROP FUNCTION public.chat_frames_lock_authority(bigint, uuid);
DROP TRIGGER chat_frames_record_ask ON public.chat_messages;
DROP FUNCTION public.chat_frames_record_ask();
DROP FUNCTION public.chat_frames_allocate(bigint, uuid, uuid, integer);
DROP TABLE public.chat_frame_turns, public.chat_frames;
ALTER TABLE public.chat_threads DROP COLUMN frame_head;
ALTER TABLE public.chat_threads FORCE ROW LEVEL SECURITY;
