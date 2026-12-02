SET LOCAL ROLE bind_test_api;
SET LOCAL bind.org_id = '00000000-0000-0000-0000-000000000002';
SET LOCAL TIME ZONE 'Pacific/Auckland';
DO $$
BEGIN
    IF (SELECT count(*) FROM audit_log) <> 32 OR (
        WITH RECURSIVE chain(hash) AS (
            SELECT hash FROM audit_log WHERE previous_hash IS NULL
            UNION ALL
            SELECT entry.hash FROM audit_log AS entry JOIN chain ON entry.previous_hash = chain.hash
        )
        SELECT count(*) FROM chain
    ) <> 32 THEN
        RAISE EXCEPTION 'concurrent appends did not form one complete chain';
    END IF;

    IF EXISTS (
        SELECT FROM audit_log AS entry
        WHERE entry.hash <> sha256(coalesce(entry.previous_hash, ''::bytea) || convert_to(
            jsonb_build_array(
                entry.id, entry.org_id, entry.project_id, entry.actor_type, entry.actor_id,
                entry.action, entry.target_type, entry.target_id, entry.client_address::text,
                entry.user_agent, entry.metadata, extract(epoch FROM entry.created_at)
            )::text, 'UTF8'
        ))
    ) THEN
        RAISE EXCEPTION 'audit hash does not match the predecessor and row content';
    END IF;
END;
$$;
