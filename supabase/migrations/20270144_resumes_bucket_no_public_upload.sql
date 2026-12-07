-- Anyone, signed in or not, could upload files of any size into the resumes
-- bucket. Nothing in the apps or the site uploads there. The policy is removed;
-- with no policy left for the bucket, only the service key can write to it.
-- Applied to production on 6 Dec 2026.
DROP POLICY IF EXISTS resumes_upload ON storage.objects;
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'storage' AND tablename = 'objects'
              AND (qual ILIKE '%resumes%' OR with_check ILIKE '%resumes%')) THEN
    RAISE EXCEPTION 'a storage policy still names the resumes bucket';
  END IF;
END
$$;
