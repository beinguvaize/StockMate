-- schema_signature() v2: the dev<->prod drift guard compares rules, not just names.
--
-- v1 listed table columns (name + type) and function signatures. Two faults:
--   1. Over the REST API the result was cut at PostgREST's 1,000-row cap, and
--      the list sorts alphabetically, so the guard compared a prefix: it stopped
--      around "product_batches" and never reached a single "fn:" entry.
--   2. Even in full it compared NAMES only. A dev function with an older body,
--      a missing trigger, a policy with a different predicate, a dropped index,
--      a revoked grant -- all passed.
--
-- v2 returns one line per object, carrying a hash of everything that decides
-- behaviour:
--   rel:   tables/views/sequences   kind, RLS on/forced, grants, owner
--   col:   columns                  type, NOT NULL, default, identity, generated
--   con:   constraints              definition
--   idx:   indexes                  definition
--   trg:   triggers                 definition + enabled state
--   pol:   RLS policies             permissive, roles, command, USING, WITH CHECK
--   fn:    functions by signature   md5(body) + args/defaults, result, volatility,
--                                   SECURITY DEFINER, search_path config, owner,
--                                   grants, language, strictness
--   view:  view definitions
--   pub:   realtime publication membership
--   ext:   extensions + version
--   type:  enums/domains
-- Each line is "<kind>:<key>" then a TAB then the details, so a key may
-- contain spaces (function signatures do) and still be cut off cleanly.
-- And a first line "meta:count <n>" so the caller can prove it received every
-- row (scripts/check-schema-drift.sh pages through the result and refuses a
-- short read).
--
-- Same name and return shape as v1, so CREATE OR REPLACE is enough. Apply to
-- BOTH projects; until both carry v2 the guard reports every line as drift.

CREATE OR REPLACE FUNCTION public.schema_signature()
RETURNS TABLE (entry text)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO 'public', 'pg_catalog'
AS $$
  WITH objs(kind, k, d) AS (
    SELECT 'rel'::text, c.relname::text,
           concat(c.relkind, ' rls=', c.relrowsecurity, ' force=', c.relforcerowsecurity,
                  ' owner=', pg_get_userbyid(c.relowner), ' acl=', left(md5(coalesce(c.relacl::text, '')), 12))
      FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE n.nspname = 'public' AND c.relkind IN ('r','p','v','m','f','S')
    UNION ALL
    SELECT 'col', c.relname || '.' || a.attname,
           concat(format_type(a.atttypid, a.atttypmod),
                  CASE WHEN a.attnotnull THEN ' not-null' END,
                  CASE WHEN d.adbin IS NOT NULL THEN ' default=' || left(md5(pg_get_expr(d.adbin, d.adrelid)), 12) END,
                  CASE WHEN a.attidentity <> '' THEN ' identity=' || a.attidentity::text END,
                  CASE WHEN a.attgenerated <> '' THEN ' generated=' || a.attgenerated::text END,
                  CASE WHEN a.attacl IS NOT NULL THEN ' acl=' || left(md5(a.attacl::text), 12) END)
      FROM pg_attribute a
      JOIN pg_class c ON c.oid = a.attrelid
      JOIN pg_namespace n ON n.oid = c.relnamespace
      LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
     WHERE n.nspname = 'public' AND c.relkind IN ('r','p','v','m','f')
       AND a.attnum > 0 AND NOT a.attisdropped
    UNION ALL
    SELECT 'con', c.relname || '.' || co.conname, left(md5(pg_get_constraintdef(co.oid)), 12)
      FROM pg_constraint co JOIN pg_class c ON c.oid = co.conrelid
      JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE n.nspname = 'public'
    UNION ALL
    SELECT 'idx', i.tablename || '.' || i.indexname, left(md5(i.indexdef), 12)
      FROM pg_indexes i WHERE i.schemaname = 'public'
    UNION ALL
    SELECT 'trg', c.relname || '.' || t.tgname,
           left(md5(pg_get_triggerdef(t.oid) || ' ' || t.tgenabled::text), 12)
      FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid
      JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE n.nspname = 'public' AND NOT t.tgisinternal
    UNION ALL
    SELECT 'pol', p.tablename || '.' || p.policyname,
           left(md5(concat(p.permissive, '|', array_to_string(p.roles, ','), '|', p.cmd, '|',
                           p.qual, '|', p.with_check)), 12)
      FROM pg_policies p WHERE p.schemaname = 'public'
    UNION ALL
    SELECT 'fn', p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')',
           concat('body=', left(md5(p.prosrc), 12),
                  ' meta=', left(md5(concat(pg_get_function_arguments(p.oid), '|',
                                            pg_get_function_result(p.oid), '|',
                                            p.provolatile, '|', p.prosecdef, '|',
                                            array_to_string(p.proconfig, ','), '|',
                                            pg_get_userbyid(p.proowner), '|',
                                            p.proacl::text, '|', p.prokind, '|',
                                            l.lanname, '|', p.proisstrict)), 12))
      FROM pg_proc p
      JOIN pg_namespace n ON n.oid = p.pronamespace
      JOIN pg_language l ON l.oid = p.prolang
     WHERE n.nspname = 'public'
    UNION ALL
    SELECT 'view', v.viewname, left(md5(v.definition), 12)
      FROM pg_views v WHERE v.schemaname = 'public'
    UNION ALL
    SELECT 'pub', pt.pubname || '.' || pt.tablename, ''
      FROM pg_publication_tables pt WHERE pt.schemaname = 'public'
    UNION ALL
    SELECT 'ext', e.extname, e.extversion FROM pg_extension e
    UNION ALL
    SELECT 'type', t.typname,
           concat(t.typtype, ' ', left(md5(coalesce((SELECT string_agg(enumlabel, ',' ORDER BY enumsortorder)
                                                      FROM pg_enum en WHERE en.enumtypid = t.oid), '')), 12))
      FROM pg_type t JOIN pg_namespace n ON n.oid = t.typnamespace
     WHERE n.nspname = 'public' AND t.typtype IN ('e','d')
  ), lines AS (
    SELECT kind || ':' || k || CASE WHEN d <> '' THEN E'\t' || d ELSE '' END AS entry FROM objs
  )
  SELECT entry FROM (
    SELECT 'meta:count ' || count(*) AS entry, 0 AS ord FROM lines
    UNION ALL
    SELECT entry, 1 FROM lines
  ) s
  ORDER BY ord, entry;
$$;

REVOKE ALL ON FUNCTION public.schema_signature() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.schema_signature() TO service_role;
