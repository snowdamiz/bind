CREATE TABLE public.chat_threads (
    project_id bigint NOT NULL REFERENCES public.projects (id) ON DELETE CASCADE,
    user_id uuid NOT NULL REFERENCES public.users (id) ON DELETE CASCADE,
    id uuid NOT NULL DEFAULT gen_random_uuid(),
    first_request_id uuid NOT NULL,
    message_count integer NOT NULL DEFAULT 0 CHECK (message_count BETWEEN 0 AND 600000),
    content_bytes integer NOT NULL DEFAULT 0 CHECK (content_bytes BETWEEN message_count AND 600000),
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (project_id, user_id, id),
    UNIQUE (project_id, user_id, first_request_id)
);

CREATE TABLE public.chat_messages (
    project_id bigint NOT NULL,
    user_id uuid NOT NULL,
    thread_id uuid NOT NULL,
    ordinal integer NOT NULL CHECK (ordinal BETWEEN 1 AND 600000),
    request_id uuid NOT NULL,
    content text NOT NULL CHECK (octet_length(content) BETWEEN 1 AND 6000),
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (project_id, user_id, thread_id, ordinal),
    UNIQUE (project_id, user_id, thread_id, request_id),
    FOREIGN KEY (project_id, user_id, thread_id)
        REFERENCES public.chat_threads (project_id, user_id, id) ON DELETE CASCADE
);

ALTER TABLE public.chat_threads ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.chat_threads FORCE ROW LEVEL SECURITY;
CREATE POLICY chat_threads_scope ON public.chat_threads USING (
    project_id = nullif(current_setting('bind.project_id', true), '')::bigint
    AND user_id = nullif(current_setting('bind.user_id', true), '')::uuid
);

ALTER TABLE public.chat_messages ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.chat_messages FORCE ROW LEVEL SECURITY;
CREATE POLICY chat_messages_scope ON public.chat_messages USING (
    project_id = nullif(current_setting('bind.project_id', true), '')::bigint
    AND user_id = nullif(current_setting('bind.user_id', true), '')::uuid
);

GRANT SELECT, INSERT ON public.chat_threads, public.chat_messages TO bind_api;
GRANT UPDATE (message_count, content_bytes) ON public.chat_threads TO bind_api;
