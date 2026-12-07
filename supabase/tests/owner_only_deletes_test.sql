-- ==============================================================
-- Owner-only deletes: price lists, estimates, serial numbers
-- ==============================================================
-- Exercises 20270151_owner_only_deletes.sql.
--
-- Two throwaway shops A and B. Users: A's owner, A's staff (STAFF), A's
-- manager (custom permissions, no OWNER), B's owner, a global admin.
--   * staff and manager: hard delete and soft delete (UPDATE deleted_at)
--     refused on all three tables with 42501 + HINT OWNER_ONLY_DELETE; an
--     estimate DELETE (routed by trg_soft_delete) refused too
--   * staff can still add, edit and un-delete
--   * A's owner: every delete goes through; an estimate DELETE soft-deletes
--   * B's owner on A's rows: refused ("of your own shop")
--   * global admin, service role, no JWT (cron), a restore: go through
--   * the trigger function cannot be called by PUBLIC / anon / authenticated
--
-- RLS is not built here, so the trigger is tested on its own (on production
-- RLS stands in front of it as well).
--
-- Self-contained: one DO block that ends in RAISE EXCEPTION (ALL OK or the
-- first failure), so nothing it writes can persist. Over MCP run the DO block
-- alone.

DO $test$
DECLARE
  ta uuid := gen_random_uuid();
  tb uuid := gen_random_uuid();
  u_owner text := gen_random_uuid()::text;
  u_staff text := gen_random_uuid()::text;
  u_mgr   text := gen_random_uuid()::text;
  u_bown  text := gen_random_uuid()::text;
  u_gadm  text := gen_random_uuid()::text;
  v_state text; v_msg text; v_hint text;
  n int;
  pass int := 0;
BEGIN
  INSERT INTO public.users (id, tenant_id, roles) VALUES
    (u_owner, ta, ARRAY['OWNER']), (u_staff, ta, ARRAY['STAFF']), (u_mgr, ta, ARRAY['MANAGER']),
    (u_bown, tb, ARRAY['OWNER']), (u_gadm, NULL, ARRAY['GLOBAL_ADMIN']);

  CREATE OR REPLACE FUNCTION pg_temp.as_user(u text, r text DEFAULT 'authenticated') RETURNS void
  LANGUAGE sql AS $f$
    SELECT set_config('request.jwt.claims', json_build_object('sub', u, 'role', r)::text, true);
  $f$;
  CREATE OR REPLACE FUNCTION pg_temp.seed(t uuid, k text) RETURNS void LANGUAGE sql AS $f$
    INSERT INTO public.price_lists (tenant_id, product_id, tier, price) VALUES (t, 'P-' || k, 'WHOLESALE', 10);
    INSERT INTO public.estimates (id, tenant_id, estimate_number, status) VALUES ('E-' || k, t, 'EST-' || k, 'DRAFT');
    INSERT INTO public.serial_numbers (id, tenant_id, serial, status) VALUES ('S-' || k, t, 'SN-' || k, 'IN_STOCK');
  $f$;
  -- run one statement; '' when it went through, else 'state|hint|message'
  CREATE OR REPLACE FUNCTION pg_temp.try(q text) RETURNS text LANGUAGE plpgsql AS $f$
  DECLARE s text; m text; h text;
  BEGIN
    EXECUTE q;
    RETURN '';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS s = RETURNED_SQLSTATE, m = MESSAGE_TEXT, h = PG_EXCEPTION_HINT;
    RETURN s || '|' || COALESCE(h, '') || '|' || m;
  END $f$;
  CREATE OR REPLACE FUNCTION pg_temp.refused(label text, got text, want_msg text) RETURNS void LANGUAGE plpgsql AS $f$
  BEGIN
    IF got NOT LIKE '42501|OWNER_ONLY_DELETE|%' || want_msg || '%' THEN
      RAISE EXCEPTION 'FAIL %: want refusal "%", got "%"', label, want_msg, got;
    END IF;
  END $f$;
  CREATE OR REPLACE FUNCTION pg_temp.ok(label text, got text) RETURNS void LANGUAGE plpgsql AS $f$
  BEGIN
    IF got <> '' THEN RAISE EXCEPTION 'FAIL %: want it to go through, got "%"', label, got; END IF;
  END $f$;

  PERFORM pg_temp.seed(ta, 'a1');

  -- ── staff and manager: refused, all three, both ways ────────────────────
  FOREACH v_msg IN ARRAY ARRAY[u_staff, u_mgr] LOOP
    PERFORM pg_temp.as_user(v_msg);
    PERFORM pg_temp.refused('non-owner hard-deletes a price',
      pg_temp.try(format('DELETE FROM public.price_lists WHERE tenant_id = %L', ta)),
      'Only the shop owner can delete a price from a price list');
    PERFORM pg_temp.refused('non-owner soft-deletes a price',
      pg_temp.try(format('UPDATE public.price_lists SET deleted_at = now() WHERE tenant_id = %L', ta)),
      'Only the shop owner can delete a price from a price list');
    PERFORM pg_temp.refused('non-owner deletes an estimate (web: UPDATE deleted_at)',
      pg_temp.try('UPDATE public.estimates SET deleted_at = now() WHERE id = ''E-a1'''),
      'Only the shop owner can delete an estimate');
    PERFORM pg_temp.refused('non-owner deletes an estimate (DELETE, soft-delete trigger)',
      pg_temp.try('DELETE FROM public.estimates WHERE id = ''E-a1'''),
      'Only the shop owner can delete an estimate');
    PERFORM pg_temp.refused('non-owner hard-deletes a serial',
      pg_temp.try('DELETE FROM public.serial_numbers WHERE id = ''S-a1'''),
      'Only the shop owner can delete a serial number');
    PERFORM pg_temp.refused('non-owner soft-deletes a serial',
      pg_temp.try('UPDATE public.serial_numbers SET deleted_at = now() WHERE id = ''S-a1'''),
      'Only the shop owner can delete a serial number');
    pass := pass + 6;
  END LOOP;
  SELECT count(*) INTO n FROM public.price_lists WHERE tenant_id = ta AND deleted_at IS NULL;
  IF n <> 1 THEN RAISE EXCEPTION 'FAIL price row should still stand, % live', n; END IF;
  SELECT count(*) INTO n FROM public.estimates WHERE id = 'E-a1' AND deleted_at IS NULL;
  IF n <> 1 THEN RAISE EXCEPTION 'FAIL estimate should still stand'; END IF;
  SELECT count(*) INTO n FROM public.serial_numbers WHERE id = 'S-a1' AND deleted_at IS NULL;
  IF n <> 1 THEN RAISE EXCEPTION 'FAIL serial should still stand'; END IF;
  pass := pass + 3;

  -- ── staff can still add, edit and un-delete ─────────────────────────────
  PERFORM pg_temp.as_user(u_staff);
  PERFORM pg_temp.ok('staff adds a price', pg_temp.try(format(
    'INSERT INTO public.price_lists (tenant_id, product_id, tier, price) VALUES (%L, ''P-new'', ''RETAIL'', 5)', ta)));
  PERFORM pg_temp.ok('staff edits a price', pg_temp.try(format(
    'UPDATE public.price_lists SET price = 12 WHERE tenant_id = %L', ta)));
  PERFORM pg_temp.ok('staff edits an estimate', pg_temp.try(
    'UPDATE public.estimates SET status = ''SENT'', grand_total = 100 WHERE id = ''E-a1'''));
  PERFORM pg_temp.ok('staff edits a serial', pg_temp.try(
    'UPDATE public.serial_numbers SET status = ''SOLD'' WHERE id = ''S-a1'''));
  PERFORM pg_temp.ok('staff adds an estimate', pg_temp.try(format(
    'INSERT INTO public.estimates (id, tenant_id, status) VALUES (''E-staff'', %L, ''DRAFT'')', ta)));
  -- an estimate the owner deleted can be brought back by staff (not a delete)
  PERFORM set_config('request.jwt.claims', '', true);
  UPDATE public.estimates SET deleted_at = now() WHERE id = 'E-staff';
  PERFORM pg_temp.as_user(u_staff);
  PERFORM pg_temp.ok('staff un-deletes', pg_temp.try('UPDATE public.estimates SET deleted_at = NULL WHERE id = ''E-staff'''));
  pass := pass + 6;

  -- ── another shop's owner: refused on A's rows ───────────────────────────
  PERFORM pg_temp.as_user(u_bown);
  PERFORM pg_temp.refused('other shop owner deletes A''s serial',
    pg_temp.try('DELETE FROM public.serial_numbers WHERE id = ''S-a1'''), 'of your own shop');
  PERFORM pg_temp.refused('other shop owner soft-deletes A''s estimate',
    pg_temp.try('UPDATE public.estimates SET deleted_at = now() WHERE id = ''E-a1'''), 'of your own shop');
  pass := pass + 2;

  -- ── A's owner: everything goes through ──────────────────────────────────
  PERFORM pg_temp.as_user(u_owner);
  PERFORM pg_temp.ok('owner deletes prices', pg_temp.try(format('DELETE FROM public.price_lists WHERE tenant_id = %L', ta)));
  SELECT count(*) INTO n FROM public.price_lists WHERE tenant_id = ta;
  IF n <> 0 THEN RAISE EXCEPTION 'FAIL owner price delete left % rows', n; END IF;
  PERFORM pg_temp.ok('owner deletes an estimate', pg_temp.try('DELETE FROM public.estimates WHERE id = ''E-a1'''));
  SELECT count(*) INTO n FROM public.estimates WHERE id = 'E-a1' AND deleted_at IS NOT NULL;
  IF n <> 1 THEN RAISE EXCEPTION 'FAIL owner estimate DELETE should soft-delete (row kept, deleted_at set)'; END IF;
  PERFORM pg_temp.ok('owner soft-deletes a serial', pg_temp.try('UPDATE public.serial_numbers SET deleted_at = now() WHERE id = ''S-a1'''));
  pass := pass + 5;

  -- ── global admin, service role, no JWT, restore ─────────────────────────
  PERFORM pg_temp.seed(ta, 'a2');
  PERFORM pg_temp.as_user(u_gadm);
  PERFORM pg_temp.ok('global admin deletes', pg_temp.try('DELETE FROM public.serial_numbers WHERE id = ''S-a2'''));
  PERFORM pg_temp.as_user(u_staff, 'service_role');
  PERFORM pg_temp.ok('service role deletes', pg_temp.try('UPDATE public.estimates SET deleted_at = now() WHERE id = ''E-a2'''));
  PERFORM set_config('request.jwt.claims', '', true);
  PERFORM pg_temp.ok('no JWT (cron, migrations) deletes', pg_temp.try(format('DELETE FROM public.price_lists WHERE tenant_id = %L', ta)));
  PERFORM pg_temp.seed(ta, 'a3');
  PERFORM pg_temp.as_user(u_staff);
  PERFORM set_config('app.restoring', 'on', true);
  PERFORM pg_temp.ok('restore stands the rule aside', pg_temp.try('DELETE FROM public.serial_numbers WHERE id = ''S-a3'''));
  SELECT count(*) INTO n FROM public.serial_numbers WHERE id = 'S-a3';
  IF n <> 0 THEN RAISE EXCEPTION 'FAIL restore delete should go through'; END IF;
  PERFORM set_config('app.restoring', '', true);
  PERFORM pg_temp.refused('rule back after restore',
    pg_temp.try('DELETE FROM public.estimates WHERE id = ''E-a3'''), 'Only the shop owner can delete an estimate');
  pass := pass + 6;

  -- ── closed to callers ───────────────────────────────────────────────────
  IF has_function_privilege('anon', 'public._trg_owner_only_delete()', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public._trg_owner_only_delete()', 'EXECUTE') THEN
    RAISE EXCEPTION 'FAIL trigger function callable by anon/authenticated';
  END IF;
  pass := pass + 1;

  RAISE EXCEPTION 'ALL OK (% checks)', pass;
END
$test$;
