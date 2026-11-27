ALTER TABLE public.chat_threads ADD COLUMN frame_head bigint NOT NULL DEFAULT 0
    CHECK (frame_head BETWEEN 0 AND 9007199254740991);

CREATE TABLE public.chat_frames (
    project_id bigint NOT NULL,
    user_id uuid NOT NULL,
    thread_id uuid NOT NULL,
    seq bigint NOT NULL CHECK (seq BETWEEN 1 AND 9007199254740991),
    request_id uuid NOT NULL,
    slot text NOT NULL CHECK (slot IN ('ask_status', 'ask_done', 'content', 'turn_done')),
    payload jsonb,
    PRIMARY KEY (project_id, user_id, thread_id, seq),
    FOREIGN KEY (project_id, user_id, thread_id, request_id)
        REFERENCES public.chat_messages (project_id, user_id, thread_id, request_id) ON DELETE CASCADE,
    CHECK ((slot IN ('ask_status', 'ask_done') AND payload IS NULL)
        OR slot = 'content' OR (slot = 'turn_done' AND payload IS NOT NULL))
);
CREATE INDEX chat_frames_by_ask ON public.chat_frames (project_id, user_id, thread_id, request_id, seq);

CREATE TABLE public.chat_frame_turns (
    project_id bigint NOT NULL,
    user_id uuid NOT NULL,
    thread_id uuid NOT NULL,
    request_id uuid NOT NULL,
    deadline timestamptz NOT NULL,
    attempt uuid,
    deletion_epoch bigint,
    first_seq bigint,
    last_seq bigint,
    digest bytea,
    expires_ns bigint,
    PRIMARY KEY (project_id, user_id, thread_id, request_id),
    FOREIGN KEY (project_id, user_id, thread_id, request_id)
        REFERENCES public.chat_messages (project_id, user_id, thread_id, request_id) ON DELETE CASCADE,
    CHECK ((attempt IS NULL) = (deletion_epoch IS NULL)),
    CHECK ((first_seq IS NULL AND last_seq IS NULL)
        OR (first_seq IS NOT NULL AND last_seq IS NOT NULL AND last_seq >= first_seq)),
    CHECK ((digest IS NULL AND expires_ns IS NULL)
        OR (octet_length(digest) = 32 AND expires_ns IS NOT NULL AND first_seq IS NOT NULL))
);
CREATE INDEX chat_frame_turns_open ON public.chat_frame_turns (project_id, user_id, thread_id, deadline, request_id)
    WHERE first_seq IS NULL;
CREATE INDEX chat_frame_turns_expiry ON public.chat_frame_turns (expires_ns) WHERE expires_ns IS NOT NULL;
CREATE INDEX chat_frame_turns_epoch ON public.chat_frame_turns (project_id, deletion_epoch)
    WHERE expires_ns IS NOT NULL;

-- The fixed functions below own access to these tables.
ALTER TABLE public.chat_frames ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.chat_frame_turns ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.chat_frames, public.chat_frame_turns FROM PUBLIC, bind_api, bind_worker;

-- The migration runner wraps this file in a transaction. The exclusive locks
-- fence old inserts during the backfill and restore FORCE before releasing it.
ALTER TABLE public.chat_threads NO FORCE ROW LEVEL SECURITY;
ALTER TABLE public.chat_messages NO FORCE ROW LEVEL SECURITY;
UPDATE public.chat_threads SET frame_head = message_count::bigint * 2;
INSERT INTO public.chat_frames (project_id, user_id, thread_id, seq, request_id, slot)
SELECT message.project_id, message.user_id, message.thread_id,
       message.ordinal::bigint * 2 + receipt.seq_offset, message.request_id, receipt.slot
FROM public.chat_messages AS message
CROSS JOIN (VALUES (-1, 'ask_status'), (0, 'ask_done')) AS receipt(seq_offset, slot);
ALTER TABLE public.chat_messages FORCE ROW LEVEL SECURITY;
ALTER TABLE public.chat_threads FORCE ROW LEVEL SECURITY;

CREATE FUNCTION public.chat_frames_allocate(p_project bigint, p_user uuid, p_thread uuid, p_count integer)
RETURNS bigint LANGUAGE sql VOLATILE SET search_path = pg_catalog
AS $$
    UPDATE public.chat_threads SET frame_head = frame_head + p_count
    WHERE (project_id, user_id, id) = (p_project, p_user, p_thread)
    RETURNING frame_head - p_count + 1
$$;

CREATE FUNCTION public.chat_frames_record_ask() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    first_frame bigint;
    writer text := coalesce(current_setting('bind.chat_frame_writer', true), '');
BEGIN
    first_frame := public.chat_frames_allocate(NEW.project_id, NEW.user_id, NEW.thread_id, 2);
    IF first_frame IS NULL OR (writer NOT IN ('v1', 'receipts_v1') AND first_frame <> NEW.ordinal::bigint * 2 - 1) THEN
        RAISE EXCEPTION 'chat frame writer upgrade required' USING ERRCODE = '55000';
    END IF;
    INSERT INTO public.chat_frames (project_id, user_id, thread_id, seq, request_id, slot)
    VALUES (NEW.project_id, NEW.user_id, NEW.thread_id, first_frame, NEW.request_id, 'ask_status'),
           (NEW.project_id, NEW.user_id, NEW.thread_id, first_frame + 1, NEW.request_id, 'ask_done');
    IF writer = 'v1' THEN
        INSERT INTO public.chat_frame_turns (project_id, user_id, thread_id, request_id, deadline)
        VALUES (NEW.project_id, NEW.user_id, NEW.thread_id, NEW.request_id, clock_timestamp() + interval '120 seconds');
    END IF;
    RETURN NEW;
END
$$;

CREATE TRIGGER chat_frames_record_ask AFTER INSERT ON public.chat_messages
FOR EACH ROW EXECUTE FUNCTION public.chat_frames_record_ask();

-- Match result-store membership, then hold the same epoch row that journal
-- append advances. The snapshot after acquiring the lock observes the winner.
CREATE FUNCTION public.chat_frames_lock_authority(p_project bigint, p_user uuid)
RETURNS bigint LANGUAGE plpgsql VOLATILE SET search_path = pg_catalog
AS $$
DECLARE
    locked_epoch bigint;
BEGIN
    IF NOT public.chat_result_lock_membership(p_project, p_user) THEN RETURN NULL; END IF;
    SELECT epoch INTO locked_epoch FROM public.deletion_project_epochs
    WHERE project_id = p_project AND org_id = nullif(current_setting('bind.org_id', true), '')::uuid
    FOR SHARE;
    IF NOT EXISTS (
        SELECT FROM public.deletion_read_snapshot(p_project) AS snapshot
        WHERE snapshot.epoch = locked_epoch AND snapshot.decision = 'exclude_records'
          AND jsonb_array_length(snapshot.rec_seqs) <= 1024
    ) THEN RETURN NULL; END IF;
    RETURN locked_epoch;
END
$$;

CREATE FUNCTION public.chat_frames_prepare_ask(p_project bigint, p_user uuid, p_start_turn boolean)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
BEGIN
    IF p_start_turn IS NULL OR public.chat_frames_lock_authority(p_project, p_user) IS NULL THEN RETURN false; END IF;
    PERFORM set_config('bind.chat_frame_writer', CASE WHEN p_start_turn THEN 'v1' ELSE 'receipts_v1' END, true);
    PERFORM set_config('synchronous_commit', 'on', true);
    RETURN true;
END
$$;

CREATE FUNCTION public.chat_frames_finish(
    turn public.chat_frame_turns, content jsonb, terminal jsonb, answer_digest bytea, expiry bigint
) RETURNS bigint LANGUAGE plpgsql VOLATILE SET search_path = pg_catalog
AS $$
DECLARE
    first_frame bigint;
    content_count integer := jsonb_array_length(content);
BEGIN
    PERFORM set_config('synchronous_commit', 'on', true);
    first_frame := public.chat_frames_allocate(turn.project_id, turn.user_id, turn.thread_id, content_count + 1);
    INSERT INTO public.chat_frames (project_id, user_id, thread_id, seq, request_id, slot, payload)
    SELECT turn.project_id, turn.user_id, turn.thread_id, first_frame + n - 1, turn.request_id, 'content', entry
    FROM jsonb_array_elements(content) WITH ORDINALITY AS entries(entry, n)
    UNION ALL
    SELECT turn.project_id, turn.user_id, turn.thread_id, first_frame + content_count,
        turn.request_id, 'turn_done', terminal;
    UPDATE public.chat_frame_turns SET first_seq = first_frame, last_seq = first_frame + content_count,
        digest = answer_digest, expires_ns = expiry
    WHERE (project_id, user_id, thread_id, request_id) =
        (turn.project_id, turn.user_id, turn.thread_id, turn.request_id);
    RETURN first_frame;
END
$$;

CREATE FUNCTION public.chat_frames_close_stale(turn public.chat_frame_turns, current_epoch bigint)
RETURNS boolean LANGUAGE plpgsql VOLATILE SET search_path = pg_catalog
AS $$
DECLARE
    reason text;
BEGIN
    IF turn.first_seq IS NOT NULL THEN RETURN true; END IF;
    IF turn.deletion_epoch IS NOT NULL AND turn.deletion_epoch <> current_epoch THEN
        reason := 'authority_changed';
    ELSIF turn.deadline <= clock_timestamp() THEN
        reason := 'turn_timeout';
    ELSE
        RETURN false;
    END IF;
    PERFORM public.chat_frames_finish(turn, '[]', jsonb_build_object('kind', 'done', 'outcome', 'failed', 'code', reason), NULL, NULL);
    RETURN true;
END
$$;

CREATE FUNCTION public.chat_frames_lock_ask(p_project bigint, p_user uuid, p_thread uuid, p_request uuid)
RETURNS boolean LANGUAGE sql VOLATILE SET search_path = pg_catalog
AS $$
    SELECT EXISTS (
        SELECT FROM public.chat_messages
        WHERE (project_id, user_id, thread_id, request_id) = (p_project, p_user, p_thread, p_request)
        FOR KEY SHARE
    )
$$;

CREATE FUNCTION public.chat_frames_claim(p_project bigint, p_user uuid, p_thread uuid, p_request uuid, p_attempt uuid)
RETURNS TABLE (status text, deletion_epoch bigint)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    current_epoch bigint := public.chat_frames_lock_authority(p_project, p_user);
    saved public.chat_frame_turns;
BEGIN
    IF current_epoch IS NULL THEN RETURN QUERY SELECT 'access_revoked'::text, NULL::bigint; RETURN; END IF;
    PERFORM 1 FROM public.chat_threads WHERE (project_id, user_id, id) = (p_project, p_user, p_thread)
    FOR NO KEY UPDATE;
    IF NOT public.chat_frames_lock_ask(p_project, p_user, p_thread, p_request) THEN
        RETURN QUERY SELECT 'closed'::text, NULL::bigint; RETURN;
    END IF;
    SELECT * INTO saved FROM public.chat_frame_turns AS turn
    WHERE (turn.project_id, turn.user_id, turn.thread_id, turn.request_id) = (p_project, p_user, p_thread, p_request);
    IF NOT FOUND OR p_attempt IS NULL OR public.chat_frames_close_stale(saved, current_epoch) THEN
        RETURN QUERY SELECT 'closed'::text, NULL::bigint;
    ELSIF saved.attempt IS NOT NULL THEN
        RETURN QUERY SELECT 'in_flight'::text, NULL::bigint;
    ELSE
        PERFORM set_config('synchronous_commit', 'on', true);
        UPDATE public.chat_frame_turns AS turn SET attempt = p_attempt, deletion_epoch = current_epoch
        WHERE (turn.project_id, turn.user_id, turn.thread_id, turn.request_id) = (p_project, p_user, p_thread, p_request);
        RETURN QUERY SELECT 'claimed'::text, current_epoch;
    END IF;
END
$$;

CREATE FUNCTION public.chat_frames_content_valid(p_content jsonb)
RETURNS boolean LANGUAGE plpgsql IMMUTABLE SET search_path = pg_catalog
AS $$
DECLARE
    text_bytes bigint;
    texts bigint;
    events bigint;
    valid boolean;
BEGIN
    IF jsonb_typeof(p_content) IS DISTINCT FROM 'array' OR octet_length(p_content::text) > 60000 THEN
        RETURN false;
    END IF;
    SELECT coalesce(sum(octet_length(entry->>'text')) FILTER (WHERE entry->>'kind' = 'text'), 0),
        count(*) FILTER (WHERE entry->>'kind' = 'text'),
        count(*) FILTER (WHERE entry->>'kind' <> 'text'),
        coalesce(bool_and(coalesce(CASE
            WHEN jsonb_typeof(entry) <> 'object' THEN false
            WHEN entry->>'kind' = 'text' THEN entry - 'text' = '{"kind":"text"}'
                AND jsonb_typeof(entry->'text') = 'string' AND octet_length(entry->>'text') > 0
            WHEN entry->>'kind' = 'result' THEN entry - 'result_id' = '{"kind":"result"}'
                AND (entry->>'result_id') COLLATE "C" ~ '^r[1-9][0-9]{0,8}$'
            WHEN entry->>'kind' = 'item' THEN entry - 'result_id' - 'item_id' = '{"kind":"item"}'
                AND (entry->>'result_id') COLLATE "C" ~ '^r[1-9][0-9]{0,8}$'
                AND (entry->>'item_id') COLLATE "C" ~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
            WHEN entry->>'kind' = 'action' THEN entry - 'action_id' = '{"kind":"action"}'
                AND (entry->>'action_id') COLLATE "C" ~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
            ELSE false END, false)), true)
    INTO text_bytes, texts, events, valid
    FROM jsonb_array_elements(p_content) AS elements(entry);
    RETURN valid AND text_bytes <= 16384 AND texts <= 128 AND events <= 20;
END
$$;

CREATE FUNCTION public.chat_frames_publish(
    p_project bigint, p_user uuid, p_thread uuid, p_request uuid, p_attempt uuid,
    p_epoch bigint, p_outcome text, p_content jsonb, p_source_expires_ns bigint
) RETURNS TABLE (status text, first_seq bigint, last_seq bigint)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    current_epoch bigint := public.chat_frames_lock_authority(p_project, p_user);
    saved public.chat_frame_turns;
    now_ns bigint;
    expiry bigint;
    receipt_digest bytea;
    first_frame bigint;
BEGIN
    IF current_epoch IS NULL THEN RETURN QUERY SELECT 'access_revoked'::text, NULL::bigint, NULL::bigint; RETURN; END IF;
    PERFORM 1 FROM public.chat_threads WHERE (project_id, user_id, id) = (p_project, p_user, p_thread)
    FOR NO KEY UPDATE;
    IF NOT public.chat_frames_lock_ask(p_project, p_user, p_thread, p_request) THEN
        RETURN QUERY SELECT 'closed'::text, NULL::bigint, NULL::bigint; RETURN;
    END IF;
    SELECT * INTO saved FROM public.chat_frame_turns AS turn
    WHERE (turn.project_id, turn.user_id, turn.thread_id, turn.request_id) = (p_project, p_user, p_thread, p_request);
    IF NOT FOUND THEN RETURN QUERY SELECT 'closed'::text, NULL::bigint, NULL::bigint; RETURN; END IF;
    IF saved.first_seq IS NULL AND public.chat_frames_close_stale(saved, current_epoch) THEN
        RETURN QUERY SELECT 'closed'::text, NULL::bigint, NULL::bigint; RETURN;
    END IF;
    IF p_epoch IS DISTINCT FROM current_epoch OR saved.deletion_epoch IS DISTINCT FROM current_epoch
        OR p_attempt IS NULL OR p_attempt IS DISTINCT FROM saved.attempt
        OR (saved.first_seq IS NOT NULL AND saved.digest IS NULL) THEN
        RETURN QUERY SELECT 'closed'::text, NULL::bigint, NULL::bigint; RETURN;
    END IF;
    IF p_outcome IS NULL OR p_outcome NOT IN ('complete', 'failed', 'cancelled')
        OR p_source_expires_ns <= 0 OR NOT public.chat_frames_content_valid(p_content) THEN
        RETURN QUERY SELECT 'frame_invalid'::text, NULL::bigint, NULL::bigint; RETURN;
    END IF;
    receipt_digest := sha256(convert_to(jsonb_build_array(p_outcome, p_content, p_source_expires_ns)::text, 'UTF8'));
    IF saved.first_seq IS NOT NULL THEN
        IF saved.digest = receipt_digest THEN
            RETURN QUERY SELECT 'committed'::text, saved.first_seq, saved.last_seq;
        ELSE
            RETURN QUERY SELECT 'frame_conflict'::text, NULL::bigint, NULL::bigint;
        END IF;
        RETURN;
    END IF;

    now_ns := (extract(epoch FROM clock_timestamp()) * 1000000000)::bigint;
    expiry := least(now_ns + 86400000000000, p_source_expires_ns);
    IF expiry <= now_ns THEN
        PERFORM public.chat_frames_finish(saved, '[]', '{"kind":"done","outcome":"failed","code":"source_expired"}', NULL, NULL);
        RETURN QUERY SELECT 'closed'::text, NULL::bigint, NULL::bigint; RETURN;
    END IF;
    first_frame := public.chat_frames_finish(saved, p_content,
        jsonb_build_object('kind', 'done', 'outcome', p_outcome), receipt_digest, expiry);
    RETURN QUERY SELECT 'committed'::text, first_frame, first_frame + jsonb_array_length(p_content);
END
$$;

CREATE FUNCTION public.chat_frames_wire(
    frame public.chat_frames, question text, reply_to bigint, content_live boolean
) RETURNS text LANGUAGE sql IMMUTABLE SET search_path = pg_catalog
AS $$
    SELECT ((CASE frame.slot
        WHEN 'ask_status' THEN jsonb_build_object('kind', 'status', 'status', 'stored', 'text', question)
        WHEN 'ask_done' THEN '{"kind":"done","outcome":"stored"}'::jsonb
        WHEN 'turn_done' THEN frame.payload
        ELSE CASE WHEN content_live AND frame.payload IS NOT NULL THEN frame.payload
            ELSE '{"kind":"status","status":"expired"}'::jsonb END
        END) || jsonb_build_object('seq', frame.seq, 'reply_to', reply_to,
            'thread_id', frame.thread_id, 'request_id', frame.request_id))::text
$$;

CREATE FUNCTION public.chat_frames_ask_receipt(
    p_project bigint, p_user uuid, p_thread uuid, p_request uuid, p_reply_to bigint
) RETURNS TABLE (body text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
BEGIN
    IF p_reply_to IS NULL OR p_reply_to NOT BETWEEN 1 AND 9007199254740991
        OR public.chat_frames_lock_authority(p_project, p_user) IS NULL THEN RETURN; END IF;
    RETURN QUERY SELECT public.chat_frames_wire(frame, ask.content, p_reply_to, false)
    FROM public.chat_frames AS frame JOIN public.chat_messages AS ask USING (project_id, user_id, thread_id, request_id)
    WHERE (frame.project_id, frame.user_id, frame.thread_id, frame.request_id) = (p_project, p_user, p_thread, p_request)
      AND frame.slot IN ('ask_status', 'ask_done')
    ORDER BY frame.seq FOR KEY SHARE OF ask;
END
$$;

CREATE FUNCTION public.chat_frames_replay(
    p_project bigint, p_user uuid, p_thread uuid, p_after bigint, p_reply_to bigint
) RETURNS TABLE (status text, head_seq bigint, seq bigint, body text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    current_epoch bigint := public.chat_frames_lock_authority(p_project, p_user);
    head bigint;
    observed_at timestamptz;
    now_ns bigint;
    stale public.chat_frame_turns;
BEGIN
    IF current_epoch IS NULL THEN RETURN QUERY SELECT 'access_revoked'::text, NULL::bigint, NULL::bigint, NULL::text; RETURN; END IF;
    SELECT frame_head INTO head FROM public.chat_threads WHERE (project_id, user_id, id) = (p_project, p_user, p_thread)
    FOR NO KEY UPDATE;
    IF NOT FOUND THEN RETURN QUERY SELECT 'thread_not_found'::text, NULL::bigint, NULL::bigint, NULL::text; RETURN; END IF;
    IF p_after IS NULL OR p_after NOT BETWEEN 0 AND head OR p_reply_to IS NULL
        OR p_reply_to NOT BETWEEN 1 AND 9007199254740991 THEN
        RETURN QUERY SELECT 'invalid_cursor'::text, NULL::bigint, NULL::bigint, NULL::text; RETURN;
    END IF;

    observed_at := clock_timestamp();
    -- Close one more stale turn than can fit in a page. If more are waiting,
    -- this page will advertise a continuation even when it started at head.
    FOR stale IN
        SELECT turn.* FROM public.chat_frame_turns AS turn
        JOIN public.chat_messages AS ask USING (project_id, user_id, thread_id, request_id)
        WHERE (turn.project_id, turn.user_id, turn.thread_id) = (p_project, p_user, p_thread)
          AND turn.first_seq IS NULL AND (turn.deadline <= observed_at OR turn.deletion_epoch <> current_epoch)
        ORDER BY turn.deadline, turn.request_id LIMIT 33 FOR KEY SHARE OF ask
    LOOP
        IF public.chat_frames_close_stale(stale, current_epoch) THEN head := head + 1; END IF;
    END LOOP;

    now_ns := (extract(epoch FROM observed_at) * 1000000000)::bigint;
    RETURN QUERY
    WITH page AS MATERIALIZED (
        SELECT frame.seq AS number, public.chat_frames_wire(frame, ask.content, p_reply_to,
            turn.deletion_epoch = current_epoch AND turn.expires_ns > now_ns) AS wire
        FROM public.chat_frames AS frame
        JOIN public.chat_messages AS ask USING (project_id, user_id, thread_id, request_id)
        LEFT JOIN public.chat_frame_turns AS turn USING (project_id, user_id, thread_id, request_id)
        WHERE (frame.project_id, frame.user_id, frame.thread_id) = (p_project, p_user, p_thread)
          AND frame.seq > p_after AND frame.seq <= head
        ORDER BY frame.seq LIMIT 32 FOR KEY SHARE OF ask
    ), contiguous AS (
        SELECT count(*) = least(head - p_after, 32) AND coalesce(max(number), p_after) =
            p_after + count(*) AS ok FROM page
    )
    SELECT CASE WHEN contiguous.ok THEN 'ok' ELSE 'thread_not_found' END,
        CASE WHEN contiguous.ok THEN head END, page.number, page.wire
    FROM contiguous LEFT JOIN page ON contiguous.ok ORDER BY page.number;
END
$$;

-- Keep positions and receipts while clearing bytes. Replay hides stale content
-- immediately, including before the bounded worker sweep has run.
CREATE FUNCTION public.chat_frames_purge(p_limit integer) RETURNS bigint
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog
AS $$
    WITH candidates AS (
        SELECT frame.project_id, frame.user_id, frame.thread_id, frame.seq
        FROM public.chat_frame_turns AS turn
        JOIN public.deletion_project_epochs AS authority USING (project_id)
        JOIN public.chat_frames AS frame USING (project_id, user_id, thread_id, request_id)
        WHERE turn.expires_ns IS NOT NULL AND frame.slot = 'content' AND frame.payload IS NOT NULL
          AND (turn.expires_ns <= (extract(epoch FROM statement_timestamp()) * 1000000000)::bigint
            OR turn.deletion_epoch <> authority.epoch)
        LIMIT greatest(0, least(coalesce(p_limit, 0), 1000)) FOR UPDATE OF frame SKIP LOCKED
    ), cleared AS (
        UPDATE public.chat_frames AS frame SET payload = NULL FROM candidates
        WHERE (frame.project_id, frame.user_id, frame.thread_id, frame.seq) =
            (candidates.project_id, candidates.user_id, candidates.thread_id, candidates.seq)
        RETURNING 1
    )
    SELECT count(*) FROM cleared
$$;

REVOKE ALL ON FUNCTION
    public.chat_frames_allocate(bigint, uuid, uuid, integer),
    public.chat_frames_record_ask(),
    public.chat_frames_lock_authority(bigint, uuid),
    public.chat_frames_prepare_ask(bigint, uuid, boolean),
    public.chat_frames_finish(public.chat_frame_turns, jsonb, jsonb, bytea, bigint),
    public.chat_frames_close_stale(public.chat_frame_turns, bigint),
    public.chat_frames_lock_ask(bigint, uuid, uuid, uuid),
    public.chat_frames_claim(bigint, uuid, uuid, uuid, uuid),
    public.chat_frames_content_valid(jsonb),
    public.chat_frames_publish(bigint, uuid, uuid, uuid, uuid, bigint, text, jsonb, bigint),
    public.chat_frames_wire(public.chat_frames, text, bigint, boolean),
    public.chat_frames_ask_receipt(bigint, uuid, uuid, uuid, bigint),
    public.chat_frames_replay(bigint, uuid, uuid, bigint, bigint),
    public.chat_frames_purge(integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION
    public.chat_frames_prepare_ask(bigint, uuid, boolean),
    public.chat_frames_claim(bigint, uuid, uuid, uuid, uuid),
    public.chat_frames_publish(bigint, uuid, uuid, uuid, uuid, bigint, text, jsonb, bigint),
    public.chat_frames_ask_receipt(bigint, uuid, uuid, uuid, bigint),
    public.chat_frames_replay(bigint, uuid, uuid, bigint, bigint) TO bind_api;
GRANT EXECUTE ON FUNCTION public.chat_frames_purge(integer) TO bind_worker;
