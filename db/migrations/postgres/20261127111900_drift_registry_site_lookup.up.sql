CREATE INDEX chat_code_template_sites_by_site
    ON public.chat_code_template_sites (project_id, repo_id, file_index_id, site_id);
