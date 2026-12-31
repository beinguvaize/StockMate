-- The client roles, the way Supabase sets them up, so a fixture can make its
-- call as `authenticated` (a signed-in app) or `anon` instead of as the owner.
-- Loaded in both modes, after the captured schema and harness.sql, before
-- prod_like_grants.sql and the pending migrations. Throwaway database only.
--
-- What is copied from Supabase, and why it matters:
--   * Default privileges: every table, function and sequence `postgres`
--     creates is granted to anon, authenticated and service_role (functions
--     also keep PUBLIC EXECUTE). That is why a migration must REVOKE what a
--     client may not touch, and why a REVOKE can break an invoker function
--     that a client reaches (fault A in 20270121).
--   * The same grants on every table and function already in the copy.
--
-- What is an APPROXIMATION (production's policies were not captured):
--   * RLS on every table with a tenant_id, with one policy for all commands:
--     tenant_id = current_tenant_id(). Production's policies are per table
--     and action (20261011) and some are stricter (e.g. the RESTRICTIVE
--     day-book policies on account_transactions, 20261128), never looser for
--     a member's own shop. A fixture that passes here can still be refused by
--     a stricter production policy; one refused here is refused there too.
--   * Tables whose name starts with '_' get RLS and no policy (no client
--     access), as the batch's own tables declare.
DO $r$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN CREATE ROLE anon NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN CREATE ROLE authenticated NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN CREATE ROLE service_role NOLOGIN; END IF;
END
$r$;

GRANT USAGE ON SCHEMA public, auth TO anon, authenticated, service_role;
GRANT ALL ON ALL TABLES IN SCHEMA public TO anon, authenticated, service_role;
GRANT ALL ON ALL SEQUENCES IN SCHEMA public TO anon, authenticated, service_role;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA public TO anon, authenticated, service_role;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA auth TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON SEQUENCES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO anon, authenticated, service_role;

DO $p$
DECLARE t text;
BEGIN
  FOR t IN SELECT c.relname FROM pg_class c
            WHERE c.relnamespace = 'public'::regnamespace AND c.relkind = 'r' LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
    IF left(t, 1) <> '_' AND EXISTS (SELECT 1 FROM pg_attribute a
                                      WHERE a.attrelid = ('public.' || quote_ident(t))::regclass
                                        AND a.attname = 'tenant_id' AND NOT a.attisdropped) THEN
      EXECUTE format('CREATE POLICY harness_tenant ON public.%I FOR ALL TO authenticated '
                     'USING (tenant_id = public.current_tenant_id()) '
                     'WITH CHECK (tenant_id = public.current_tenant_id())', t);
    ELSIF left(t, 1) <> '_' THEN
      EXECUTE format('CREATE POLICY harness_open ON public.%I FOR ALL TO authenticated USING (true) WITH CHECK (true)', t);
    END IF;
  END LOOP;
END
$p$;

-- The harness's own helpers are called as the client role too.
GRANT USAGE ON SCHEMA harness TO anon, authenticated, service_role;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA harness TO anon, authenticated, service_role;
SELECT 'client roles: Supabase default privileges, RLS with a tenant policy (approximation, see header)';
