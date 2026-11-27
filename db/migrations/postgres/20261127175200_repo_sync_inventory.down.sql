DROP FUNCTION public.repo_sync_read_inventory_entries(bigint, text, integer, integer);
DROP FUNCTION public.repo_sync_read_inventory(bigint);
DROP FUNCTION public.repo_sync_seal_inventory(jsonb, bigint, integer, text);
DROP FUNCTION public.repo_sync_record_inventory_page(jsonb, bigint, jsonb);
DROP FUNCTION public.repo_sync_inventory_path_kind(public.repo_relative_path);
DROP FUNCTION public.repo_sync_lock_inventory_phase(jsonb, bigint);
DROP VIEW public.repo_sync_inventory_result;
DROP TABLE public.repo_sync_inventory_seals;
DROP TABLE public.repo_sync_inventory_entries;
