DROP FUNCTION public.github_record_verified_uninstall(bigint),
    public.github_uninstall_checkout_targets(bigint),
    public.github_lock_uninstall_checkout(bigint, uuid, bigint, bigint),
    public.github_finish_uninstall_checkout(bigint, uuid, bigint, bigint);

CREATE OR REPLACE FUNCTION public.github_observe_installation(p_installation bigint, p_status text) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
    previous_status text;
BEGIN
    IF p_installation IS NULL OR p_installation <= 0 OR p_status IS NULL
        OR p_status NOT IN ('unclaimed', 'active', 'suspended', 'revoked') THEN RETURN false; END IF;

    IF p_status <> 'active' THEN
        INSERT INTO public.github_installations (installation_id, status) VALUES (p_installation, p_status)
            ON CONFLICT (installation_id) DO NOTHING;
    END IF;
    SELECT status INTO previous_status FROM public.github_installations WHERE installation_id = p_installation FOR UPDATE;
    IF NOT FOUND OR (previous_status = 'revoked' AND p_status <> 'revoked') THEN RETURN false; END IF;

    IF p_status = 'revoked' THEN
        UPDATE public.github_installations SET status = 'revoked' WHERE installation_id = p_installation;
        DELETE FROM public.github_installation_repositories WHERE installation_id = p_installation;
    ELSIF p_status = 'suspended' THEN
        UPDATE public.github_installations SET status = 'suspended' WHERE installation_id = p_installation;
    ELSIF p_status = 'active' AND previous_status = 'suspended' THEN
        UPDATE public.github_installations SET status = CASE WHEN org_id IS NULL THEN 'unclaimed' ELSE 'active' END
            WHERE installation_id = p_installation;
    END IF;
    RETURN true;
END;
$$;

DROP FUNCTION public.github_capture_uninstall(bigint, uuid);
DROP TABLE public.github_uninstall_targets, public.github_installation_uninstalls;
