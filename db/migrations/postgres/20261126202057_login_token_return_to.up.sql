ALTER TABLE public.login_tokens ADD COLUMN return_to text NOT NULL DEFAULT '/';
