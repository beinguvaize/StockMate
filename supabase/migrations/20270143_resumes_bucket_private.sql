-- The resumes bucket was public: any file in it could be read by anyone holding
-- its link. Nothing in the apps reads it through a public link (no
-- job_applications row holds one). Reading now needs a signed link or the
-- service key. Uploads are unchanged.
-- Applied to production on 6 Dec 2026.
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.job_applications WHERE resume_url LIKE '%/object/public/resumes/%') THEN
    RAISE EXCEPTION 'job_applications holds public resume links; they would stop opening';
  END IF;
  UPDATE storage.buckets SET public = false WHERE id = 'resumes';
  IF NOT EXISTS (SELECT 1 FROM storage.buckets WHERE id = 'resumes' AND public = false) THEN
    RAISE EXCEPTION 'resumes bucket is missing or still public';
  END IF;
END
$$;
