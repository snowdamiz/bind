DROP TRIGGER loader_remove_claimed_observation ON public.loader_segments;
DROP FUNCTION public.loader_remove_claimed_observation();
DROP FUNCTION public.loader_observe_segments(integer, bigint, text, text, bigint[]);
DROP TABLE public.loader_unclaimed_segments;
