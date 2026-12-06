-- Anyone, signed in or not, could add rows to job_applications. No form in the
-- apps or the site writes there and the table is empty. The policy is removed;
-- with row security on and no policy left, only the service key can write.
-- Applied to production on 6 Dec 2026.
DROP POLICY IF EXISTS jobapp_insert ON public.job_applications;
ALTER TABLE public.job_applications ENABLE ROW LEVEL SECURITY;
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'public' AND tablename = 'job_applications'
              AND cmd IN ('INSERT', 'ALL') AND roles && ARRAY['anon', 'public']::name[]) THEN
    RAISE EXCEPTION 'job_applications can still be written without signing in';
  END IF;
  IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'public.job_applications'::regclass) THEN
    RAISE EXCEPTION 'row security is off on job_applications';
  END IF;
END
$$;
