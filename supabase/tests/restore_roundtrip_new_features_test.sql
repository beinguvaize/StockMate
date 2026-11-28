-- ==============================================================
-- Restore round trip over every feature added on 28 Nov - 2 Dec 2026
-- ==============================================================
-- restore_test.sql proves the round trip on an existing shop. This one builds
-- a throwaway shop that touches everything added since: phone delta sync
-- (updated_at triggers on 20 shop tables, hard-delete tombstones,
-- phone_sync_probe), purchase tax columns, Day Book, bulk_add_products,
-- client and supplier payment functions, van dispatch,
-- set_production_order_qty, staff advances and the advance-aware pay run.
--
--   1. INVENTORY  no trigger on a shop table that fires on INSERT or DELETE
--                 is unguarded; the UPDATE-only ones are listed, and the
--                 round trip proves restore never fires them.
--   2. ROUND TRIP the backup is taken through export_shop_table, and every
--                 updated_at in it is moved back 7 days, as if the file were a
--                 week old. In one transaction now() never moves, so this is
--                 the only way an updated_at stamped during the restore would
--                 show. After restore, every shop table must equal the file
--                 row for row: count plus md5 over every column. The one
--                 designed exception: invoice_counters.last_number keeps the
--                 higher of file and live (no bill number is ever reissued).
--   3. CHECKS     restore time; the GL balance check forced immediately; no
--                 tombstone written by the restore; the probe sees no change
--                 by watermark but reports restored_at = the restore; per-row
--                 trigger cost under app.restoring (EXPLAIN ANALYZE); a backup
--                 without the staff-advance tables is refused; a file whose
--                 rows lack the new purchase tax keys restores them blank; one
--                 lacking a NOT NULL column fails whole and changes nothing.
--
-- Leaves NOTHING behind: the shop and all of it live in a sub-transaction that
-- always ends in an exception. Results land in _restore_rt_results.
-- Runs as is over the Supabase MCP (execute_sql) or psql. DEV ONLY.

CREATE TEMP TABLE IF NOT EXISTS _restore_rt_results (n serial, check_name text, outcome text);
TRUNCATE _restore_rt_results;

DO $test$
DECLARE
  x     text := substr(md5(random()::text || clock_timestamp()::text), 1, 8);
  t     uuid := gen_random_uuid();
  u     text := gen_random_uuid()::text;
  cash  text; bank text; wh uuid; vl uuid; veh text;
  p1 text; p2 text; svc text; cl text; sup text; e1 text; adv text; run text;
  db1 text; db2 text; ord uuid; bm uuid; po uuid; route text; stop1 uuid; stop2 uuid;
  r      record;
  v_job  uuid;
  v_job2 uuid;
  v_page jsonb;
  v_off  int; v_chunk int;
  v_bad  text;
  v_n    int;
  v_t0   timestamptz;
  v_ms   numeric;
  v_tomb0 int; v_tomb1 int;
  v_probe jsonb;
  v_res  jsonb;
  v_plan jsonb;
  v_msg  text;
  ok     text[] := ARRAY[]::text[];
  strip  text[] := ARRAY['taxable_amount','tax_rate','cgst_amount','sgst_amount','igst_amount',
                         'itc_eligible','supplier_gstin','place_of_supply'];
BEGIN
  -- ── 1. inventory ─────────────────────────────────────────────────────────
  SELECT string_agg(DISTINCT cl2.relname || '.' || tg.tgname, ', ')
    INTO v_bad
    FROM pg_trigger tg
    JOIN pg_class cl2 ON cl2.oid = tg.tgrelid
    JOIN pg_proc p ON p.oid = tg.tgfoid
   WHERE cl2.relname IN (SELECT table_name FROM public.shop_backup_tables())
     AND NOT tg.tgisinternal
     AND (tg.tgtype & 4 = 4 OR tg.tgtype & 8 = 8 OR tg.tgtype & 32 = 32)
     AND position('is_restoring()' in p.prosrc) = 0
     AND p.proname <> 'gl_assert_journal_balanced';
  IF v_bad IS NOT NULL THEN
    RAISE EXCEPTION 'restore_rt: unguarded INSERT/DELETE/TRUNCATE triggers: %', v_bad;
  END IF;
  SELECT count(*) INTO v_n
    FROM pg_trigger tg JOIN pg_class cl2 ON cl2.oid = tg.tgrelid JOIN pg_proc p ON p.oid = tg.tgfoid
   WHERE cl2.relname IN (SELECT table_name FROM public.shop_backup_tables())
     AND NOT tg.tgisinternal AND tg.tgtype & 28 = 16
     AND position('is_restoring()' in p.prosrc) = 0;
  ok := ok || format('inventory|OK: every INSERT/DELETE trigger guarded; %s UPDATE-only triggers unguarded (round trip proves none fires)', v_n);

  BEGIN
    cash := 'ACC-C-' || x; bank := 'ACC-B-' || x; wh := gen_random_uuid(); veh := 'VEH-' || x;
    p1 := 'P1-' || x; p2 := 'P2-' || x; svc := 'SVC-' || x; cl := 'CL-' || x; sup := 'SUP-' || x;
    e1 := 'EMP-' || x; adv := 'ADV-' || x; run := 'RUN-' || x; db1 := 'DB1-' || x; db2 := 'DB2-' || x;

    -- ── the throwaway shop ─────────────────────────────────────────────────
    INSERT INTO public.tenants (id, name, slug, plan, status)
    VALUES (t, 'Restore RT ' || x, 'restore-rt-' || x, 'PRO', 'ACTIVE');
    INSERT INTO public.users (id, name, email, roles, tenant_id)
    VALUES (u, 'Owner', 'owner-' || x || '@example.test', ARRAY['OWNER'], t);
    PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
    PERFORM set_config('request.jwt.claim.sub', u, true);

    INSERT INTO public.business_profile (id, tenant_id, name, gst_no, state, state_code, tax_mode, gst_registration_type)
    VALUES ('BP-' || x, t, 'Restore RT', '29ABCDE1234F1Z5', 'Karnataka', '29', 'EXCLUSIVE', 'REGULAR');
    INSERT INTO public.accounts (id, tenant_id, name, type, is_default) VALUES
      (cash, t, 'Cash', 'CASH', true), (bank, t, 'Bank', 'BANK', false);
    INSERT INTO public.inventory_locations (id, tenant_id, name, type, created_at)
    VALUES (wh, t, 'Main', 'WAREHOUSE', now() - interval '1 day');

    -- products: two goods with batches, one service; one more through bulk add
    INSERT INTO public.products (id, tenant_id, name, "sellingPrice", "costPrice", tax_rate) VALUES
      (p1, t, 'Rice 1kg', 60, 40, 5), (p2, t, 'Oil 1L', 150, 110, 5);
    INSERT INTO public.products (id, tenant_id, name, "sellingPrice", "costPrice", product_type)
    VALUES (svc, t, 'Delivery', 30, 0, 'SERVICE');
    PERFORM public.adjust_inventory_atomic(p1, wh, 100, 'opening', 'system', t, NULL, NULL, NULL, false, 40);
    PERFORM public.adjust_inventory_atomic(p2, wh, 50,  'opening', 'system', t, NULL, NULL, NULL, false, 110);
    v_res := public.bulk_add_products(t, 'REQ-' || x,
               jsonb_build_array(jsonb_build_object('id', 'P3-' || x, 'name', 'Sugar 1kg', 'sellingPrice', 50,
                                                    'costPrice', 38, 'stock', 20, 'taxRate', 5)));
    IF NOT COALESCE((v_res ->> 'ok')::boolean, false) THEN RAISE EXCEPTION 'seed bulk_add_products: %', v_res; END IF;

    INSERT INTO public.clients (id, tenant_id, name, phone) VALUES (cl, t, 'Kumar Stores', '9000000001');
    INSERT INTO public.clients (id, tenant_id, name) VALUES ('CLX-' || x, t, 'Gone client');
    DELETE FROM public.clients WHERE id = 'CLX-' || x;                    -- soft delete
    INSERT INTO public.suppliers (id, tenant_id, name, gstin) VALUES (sup, t, 'Agro Traders', '29AAACA1234A1Z5');

    -- purchase with saved tax, on credit, then a supplier payment
    PERFORM public.process_purchase('PUR-' || x, p1, 10, 420, sup, 'CREDIT', current_date::text, 'rt', u, wh, t,
                                    'BILL-' || x, 0, 400, 5, 10, 10, 0, true, NULL, '29');
    IF (SELECT tax_rate FROM public.purchases WHERE id = 'PUR-' || x) IS DISTINCT FROM 5 THEN
      RAISE EXCEPTION 'seed purchase: tax not saved';
    END IF;
    PERFORM public.settle_supplier_payment('SP-' || x, t, sup, 200, 'CASH', current_date, NULL, 'rt');

    -- sales: cash with a service line; credit to a client, then a client payment
    PERFORM public.process_sale('S1-' || x, NULL,
      jsonb_build_array(jsonb_build_object('id', p1, 'name', 'Rice 1kg', 'quantity', 2, 'rate', 60),
                        jsonb_build_object('id', svc, 'name', 'Delivery', 'quantity', 1, 'rate', 30)),
      150, 'CASH', 'PAID', current_date::text, u::uuid, wh, NULL, t);
    PERFORM public.process_sale('S2-' || x, cl,
      jsonb_build_array(jsonb_build_object('id', p2, 'name', 'Oil 1L', 'quantity', 3, 'rate', 150)),
      450, 'CREDIT', 'PENDING', current_date::text, u::uuid, wh, NULL, t);
    PERFORM public.settle_client_payment('CP-' || x, t, cl, 200, current_date, 'CASH', 'rt', u);

    -- expenses, staff advance with a recovery through an advance-aware pay run
    INSERT INTO public.expenses (id, tenant_id, category, amount, note, date, payment_method)
    VALUES ('EXP-' || x, t, 'Rent', 5000, 'rt', current_date::text, 'CASH');
    INSERT INTO public.employees (id, tenant_id, name, pay_type, salary, status)
    VALUES (e1, t, 'Asha', 'MONTHLY', 12000, 'ACTIVE');
    PERFORM public.give_staff_advance(t, adv, e1, 3000, cash, current_date - 3, 1000, 'rt');
    v_res := public.process_payroll_run(t, run, to_char(current_date, 'YYYY-MM'), 'CASH',
               jsonb_build_array(jsonb_build_object('employeeId', e1, 'employeeName', 'Asha', 'payType', 'MONTHLY',
                 'basePay', 12000, 'netPay', 12000, 'overtime', 0, 'commission', 0, 'bonus', 0, 'deductions', 0)),
               NULL, '{"advance_aware": true}');
    IF NOT EXISTS (SELECT 1 FROM public.expenses WHERE tenant_id = t AND payment_method = 'ADVANCE') THEN
      RAISE EXCEPTION 'seed payroll: no ADVANCE expense (%)', v_res;
    END IF;

    -- day book: two days, one hard-deleted (tombstone)
    INSERT INTO public.day_book (id, tenant_id, date, location_id, opening_balance) VALUES
      (db1, t, current_date::text, wh, 1000), (db2, t, (current_date - 1)::text, wh, 500);
    DELETE FROM public.day_book WHERE id = db2;

    -- an order and a production order rescaled
    INSERT INTO public.orders (id, tenant_id, order_number, status, client_id, items, grand_total)
    VALUES (gen_random_uuid(), t, 'ORD-' || x, 'DRAFT', cl, jsonb_build_array(jsonb_build_object('productId', p1, 'qty', 5)), 300)
    RETURNING id INTO ord;
    INSERT INTO public.bom (tenant_id, finished_product_id, name, output_qty) VALUES (t, p2, 'Oil pack', 1) RETURNING id INTO bm;
    INSERT INTO public.bom_components (tenant_id, bom_id, raw_product_id, quantity, unit) VALUES (t, bm, p1, 2, 'BASE');
    INSERT INTO public.production_orders (tenant_id, bom_id, finished_product_id, qty_produced)
    VALUES (t, bm, p2, 5) RETURNING id INTO po;
    INSERT INTO public.production_order_materials (tenant_id, production_order_id, raw_product_id, qty_consumed)
    VALUES (t, po, p1, 10);
    PERFORM public.set_production_order_qty(po, t, 3);

    -- van: vehicle (its location comes from the trigger), load, dispatch, stops
    INSERT INTO public.vehicles (id, tenant_id, name, status) VALUES (veh, t, 'Van 1', 'ACTIVE');
    SELECT id INTO vl FROM public.inventory_locations WHERE tenant_id = t AND type = 'VEHICLE' AND reference_id = veh;
    PERFORM public.adjust_inventory_atomic(p1, wh, -5, 'Van load to vehicle ' || veh, 'system', t);
    PERFORM public.adjust_inventory_atomic(p1, vl,  5, 'Van load from warehouse', 'system', t);
    route := public.dispatch_vehicle_route(veh, 'drv', 'Route', 0, '[]'::jsonb,
               jsonb_build_array(jsonb_build_object('productId', p1, 'quantity', 5)), t);
    PERFORM public.lock_van_opening_stock(veh, route, t);
    INSERT INTO public.route_stops (id, tenant_id, route_id, client_id, client_name, sequence)
    VALUES (gen_random_uuid(), t, route::uuid, cl, 'Kumar Stores', 1) RETURNING id INTO stop1;
    INSERT INTO public.route_stops (id, tenant_id, route_id, client_name, sequence)
    VALUES (gen_random_uuid(), t, route::uuid, 'Dropped', 2) RETURNING id INTO stop2;
    DELETE FROM public.route_stops WHERE id = stop2;                     -- tombstone

    SELECT count(*) INTO v_n FROM public._sync_tombstones WHERE tenant_id = t;
    IF v_n < 2 THEN RAISE EXCEPTION 'seed: expected tombstones, found %', v_n; END IF;

    -- ── 2. backup through the app's export, aged 7 days ────────────────────
    CREATE TEMP TABLE _a (tbl text, j jsonb) ON COMMIT DROP;
    CREATE TEMP TABLE _c (tbl text, j jsonb) ON COMMIT DROP;
    CREATE TEMP TABLE _l (tag text, tbl text, md5 text) ON COMMIT DROP;

    v_job := public.restore_begin(t, '{"source":"restore_rt"}');
    FOR r IN SELECT * FROM public.shop_backup_tables() LOOP
      v_off := 0; v_chunk := 0;
      LOOP
        v_page := public.export_shop_table(t, r.table_name, v_off, 1000);
        SELECT COALESCE(jsonb_agg(CASE WHEN e ->> 'updated_at' IS NOT NULL
                                       THEN jsonb_set(e, '{updated_at}', to_jsonb((e ->> 'updated_at')::timestamptz - interval '7 days'))
                                       ELSE e END ORDER BY o), '[]'::jsonb)
          INTO v_page FROM jsonb_array_elements(v_page) WITH ORDINALITY q(e, o);
        IF r.mode = 'RESTORE' THEN
          EXECUTE format('INSERT INTO _a SELECT %L, to_jsonb(jsonb_populate_record(NULL::public.%I, e)) FROM jsonb_array_elements($1) e',
                         r.table_name, r.table_name) USING v_page;
        END IF;
        PERFORM public.restore_stage(v_job, r.table_name, v_chunk, v_page);
        EXIT WHEN jsonb_array_length(v_page) < 1000;
        v_off := v_off + 1000; v_chunk := v_chunk + 1;
      END LOOP;
      EXECUTE format('INSERT INTO _l SELECT ''L0'', %L, md5(COALESCE(string_agg(to_jsonb(z)::text, ''|'' ORDER BY to_jsonb(z)::text), ''''))
                        FROM public.%I z WHERE tenant_id::text = $1', r.table_name, r.table_name) USING t::text;
    END LOOP;

    -- ── change and delete after the backup, through the real paths ─────────
    UPDATE public.products SET "sellingPrice" = 65 WHERE id = p1;
    UPDATE public.purchases SET notes = 'changed after backup' WHERE id = 'PUR-' || x;
    PERFORM public.process_sale('S3-' || x, NULL,
      jsonb_build_array(jsonb_build_object('id', p1, 'name', 'Rice 1kg', 'quantity', 1, 'rate', 65)),
      65, 'CASH', 'PAID', current_date::text, u::uuid, wh, NULL, t);
    DELETE FROM public.expenses WHERE id = 'EXP-' || x;                 -- soft delete + ledger
    DELETE FROM public.day_book WHERE id = db1;                         -- hard delete + tombstone
    DELETE FROM public.route_stops WHERE id = stop1;                    -- hard delete + tombstone
    PERFORM public.settle_staff_advance(t, 'OP-' || x, e1, 'COLLECT', 500, cash, current_date);
    UPDATE public.orders SET status = 'CONFIRMED' WHERE id = ord;

    FOR r IN SELECT * FROM public.shop_backup_tables() LOOP
      EXECUTE format('INSERT INTO _l SELECT ''L1'', %L, md5(COALESCE(string_agg(to_jsonb(z)::text, ''|'' ORDER BY to_jsonb(z)::text), ''''))
                        FROM public.%I z WHERE tenant_id::text = $1', r.table_name, r.table_name) USING t::text;
    END LOOP;
    SELECT count(*) INTO v_n FROM _l a JOIN _l b ON a.tbl = b.tbl WHERE a.tag = 'L0' AND b.tag = 'L1' AND a.md5 <> b.md5;
    IF v_n = 0 THEN RAISE EXCEPTION 'restore_rt: the changes after the backup changed nothing'; END IF;

    SELECT count(*) INTO v_tomb0 FROM public._sync_tombstones WHERE tenant_id = t;

    -- ── restore, timed ─────────────────────────────────────────────────────
    -- invoice numbering is the one deliberate exception: restore keeps the
    -- higher of the file's and the live counter, so a bill number issued after
    -- the backup is never issued again. Kept aside to check exactly that.
    CREATE TEMP TABLE _ic ON COMMIT DROP AS
      SELECT fy, series, last_number FROM public.invoice_counters WHERE tenant_id = t;

    v_t0 := clock_timestamp();
    v_res := public.restore_apply(v_job);
    v_ms := round(extract(epoch FROM clock_timestamp() - v_t0) * 1000, 1);

    FOR r IN SELECT * FROM public.shop_backup_tables() WHERE mode = 'RESTORE' LOOP
      EXECUTE format('INSERT INTO _c SELECT %L, to_jsonb(z) FROM public.%I z WHERE tenant_id::text = $1',
                     r.table_name, r.table_name) USING t::text;
    END LOOP;

    SELECT string_agg(format('%s/%s file %s live %s restored %s', a.j ->> 'fy', a.j ->> 'series',
                             a.j ->> 'last_number', k.last_number, c.j ->> 'last_number'), ', ')
      INTO v_bad
      FROM _a a
      JOIN _c c ON c.tbl = a.tbl AND c.j ->> 'fy' = a.j ->> 'fy' AND c.j ->> 'series' = a.j ->> 'series'
      LEFT JOIN _ic k ON k.fy = a.j ->> 'fy' AND k.series = a.j ->> 'series'
     WHERE a.tbl = 'invoice_counters'
       AND (c.j ->> 'last_number')::bigint <> GREATEST((a.j ->> 'last_number')::bigint, COALESCE(k.last_number, 0));
    IF v_bad IS NOT NULL THEN
      RAISE EXCEPTION 'restore_rt: invoice counter is not the higher of file and live: %', v_bad;
    END IF;
    WITH xa AS (SELECT tbl, CASE WHEN tbl = 'invoice_counters' THEN j - 'last_number' ELSE j END j FROM _a),
         xc AS (SELECT tbl, CASE WHEN tbl = 'invoice_counters' THEN j - 'last_number' ELSE j END j FROM _c),
         fa AS (SELECT tbl, count(*) n, md5(string_agg(j::text, '|' ORDER BY j::text)) h FROM xa GROUP BY tbl),
         fc AS (SELECT tbl, count(*) n, md5(string_agg(j::text, '|' ORDER BY j::text)) h FROM xc GROUP BY tbl)
    SELECT string_agg(COALESCE(fa.tbl, fc.tbl) || format(' (file %s rows, restored %s)', COALESCE(fa.n, 0), COALESCE(fc.n, 0)), ', ')
      INTO v_bad
      FROM fa FULL JOIN fc ON fa.tbl = fc.tbl
     WHERE fa.h IS DISTINCT FROM fc.h;
    IF v_bad IS NOT NULL THEN
      -- name the columns that moved, to say why
      v_bad := v_bad || ' | columns: ' || COALESCE((
        SELECT string_agg(DISTINCT a.tbl || '.' || k.key, ', ')
          FROM _a a JOIN _c c ON a.tbl = c.tbl AND a.j ->> 'id' = c.j ->> 'id'
          CROSS JOIN LATERAL jsonb_each(a.j) k
         WHERE a.j <> c.j AND (c.j -> k.key) IS DISTINCT FROM k.value), 'no id match')
        || ' | file only: ' || COALESCE((SELECT left(string_agg(tbl || ' ' || j::text, ' ;; '), 1500)
                                          FROM (SELECT tbl, j FROM _a EXCEPT ALL SELECT tbl, j FROM _c) d), '-')
        || ' | restored only: ' || COALESCE((SELECT left(string_agg(tbl || ' ' || j::text, ' ;; '), 1500)
                                          FROM (SELECT tbl, j FROM _c EXCEPT ALL SELECT tbl, j FROM _a) d), '-');
      RAISE EXCEPTION 'restore_rt: after restore these tables differ from the file: %', v_bad;
    END IF;
    ok := ok || format('round trip|OK: %s tables, %s rows equal to the file (count + md5 of every column incl. aged updated_at and purchase tax; invoice_counters.last_number kept at the higher, by design); restore_apply %s ms (cap 8000)',
                       (SELECT count(DISTINCT tbl) FROM _a), (SELECT count(*) FROM _a), v_ms);

    -- the deferred GL balance check, forced now
    SET CONSTRAINTS ALL IMMEDIATE;
    SET CONSTRAINTS ALL DEFERRED;
    ok := ok || 'GL balanced|OK: deferred journal-balance check passed after the restore'::text;

    SELECT count(*) INTO v_tomb1 FROM public._sync_tombstones WHERE tenant_id = t;
    IF v_tomb1 <> v_tomb0 THEN RAISE EXCEPTION 'restore_rt: the restore wrote % tombstones', v_tomb1 - v_tomb0; END IF;
    ok := ok || format('tombstones|OK: restore wrote none (%s kept from before)', v_tomb1);

    -- the phone: watermark of an hour ago sees nothing (rows carry the file's
    -- updated_at), but restored_at is the restore, so it reloads in full
    v_probe := public.phone_sync_probe(t, jsonb_build_object(
                 'sales', (now() - interval '1 hour')::text, 'products', (now() - interval '1 hour')::text,
                 'day_book', (now() - interval '1 hour')::text, '_signals', true));
    IF (v_probe ->> 'restored_at')::timestamptz IS DISTINCT FROM
       (SELECT applied_at FROM public.restore_jobs WHERE id = v_job) THEN
      RAISE EXCEPTION 'restore_rt: probe restored_at % is not the restore', v_probe ->> 'restored_at';
    END IF;
    IF (v_probe #>> '{t,sales,c}')::int <> 0 OR (v_probe #>> '{t,products,c}')::int <> 0 THEN
      RAISE EXCEPTION 'restore_rt: a watermark saw restored rows as changed: %', v_probe;
    END IF;
    ok := ok || format('phone probe|OK: watermark counts 0, restored_at = applied_at %s -> phone reloads in full', v_probe ->> 'restored_at');

    -- per-row trigger cost under app.restoring: 2000 day_book rows out and back
    INSERT INTO public.day_book (id, tenant_id, date, location_id, opening_balance)
    SELECT 'DBX-' || x || '-' || g, t, ('2020-01-01'::date + g)::text, wh, g FROM generate_series(1, 2000) g;
    CREATE TEMP TABLE _dbx ON COMMIT DROP AS SELECT * FROM public.day_book WHERE id LIKE 'DBX-' || x || '-%';
    PERFORM set_config('app.restoring', 'on', true);
    EXECUTE format('EXPLAIN (ANALYZE, FORMAT JSON) DELETE FROM public.day_book WHERE id LIKE %L', 'DBX-' || x || '-%') INTO v_plan;
    v_msg := format('DELETE 2000 day_book: %s ms total, triggers %s',
                    round((v_plan -> 0 ->> 'Execution Time')::numeric, 1),
                    (SELECT string_agg(tr ->> 'Trigger Name' || '=' || round((tr ->> 'Time')::numeric, 1) || 'ms', ' ')
                       FROM jsonb_array_elements(v_plan -> 0 -> 'Triggers') tr));
    EXECUTE 'EXPLAIN (ANALYZE, FORMAT JSON) INSERT INTO public.day_book SELECT * FROM _dbx' INTO v_plan;
    v_msg := v_msg || format('; INSERT 2000: %s ms, triggers %s',
                    round((v_plan -> 0 ->> 'Execution Time')::numeric, 1),
                    COALESCE((SELECT string_agg(tr ->> 'Trigger Name' || '=' || round((tr ->> 'Time')::numeric, 1) || 'ms', ' ')
                       FROM jsonb_array_elements(v_plan -> 0 -> 'Triggers') tr), 'none'));
    PERFORM set_config('app.restoring', '', true);
    SELECT count(*) INTO v_n FROM public._sync_tombstones WHERE tenant_id = t;
    IF v_n <> v_tomb1 THEN RAISE EXCEPTION 'restore_rt: a delete under app.restoring wrote tombstones'; END IF;
    ok := ok || ('trigger cost|' || v_msg);

    -- ── a backup taken before these migrations: no staff-advance tables ────
    BEGIN
      v_job2 := public.restore_begin(t, '{"source":"restore_rt:old"}');
      FOR r IN SELECT * FROM public.shop_backup_tables()
                WHERE mode = 'RESTORE' AND table_name NOT IN ('staff_advances', 'staff_advance_entries') LOOP
        PERFORM public.restore_stage(v_job2, r.table_name, 0,
                  COALESCE((SELECT jsonb_agg(j) FROM _a WHERE tbl = r.table_name), '[]'::jsonb));
      END LOOP;
      PERFORM public.restore_apply(v_job2);
      RAISE EXCEPTION 'restore_rt: a backup without the staff-advance tables was NOT refused';
    EXCEPTION WHEN OTHERS THEN
      IF SQLERRM NOT LIKE 'RESTORE_REFUSED: this backup does not contain staff_advance_entries, staff_advances%' THEN RAISE; END IF;
    END;
    ok := ok || 'old backup|OK: refused, RESTORE_REFUSED: does not contain staff_advance_entries, staff_advances'::text;

    -- ── a file whose purchase rows lack the new tax keys ───────────────────
    BEGIN
      v_job2 := public.restore_begin(t, '{"source":"restore_rt:no-tax-keys"}');
      FOR r IN SELECT * FROM public.shop_backup_tables() WHERE mode = 'RESTORE' LOOP
        PERFORM public.restore_stage(v_job2, r.table_name, 0,
                  COALESCE((SELECT jsonb_agg(CASE WHEN r.table_name = 'purchases' THEN j - strip ELSE j END)
                              FROM _a WHERE tbl = r.table_name), '[]'::jsonb));
      END LOOP;
      PERFORM public.restore_apply(v_job2);
      SELECT count(*) INTO v_n FROM public.purchases
       WHERE tenant_id = t AND tax_rate IS NULL AND taxable_amount IS NULL AND itc_eligible IS NULL;
      RAISE EXCEPTION 'restore_rt:keys-ok:%', v_n;
    EXCEPTION WHEN OTHERS THEN
      IF SQLERRM NOT LIKE 'restore_rt:keys-ok:%' THEN RAISE; END IF;
      v_n := split_part(SQLERRM, ':', 3)::int;
    END;
    ok := ok || format('missing tax keys|OK: restored, %s purchase row(s) with tax blank (NULL = not recorded)', v_n);

    -- ── a file whose employees lack paid_leave_per_month (NOT NULL) ───────
    -- A real pre-migration file never gets here (the missing staff-advance
    -- tables refuse it first). If one did, the restore must fail whole.
    BEGIN
      v_job2 := public.restore_begin(t, '{"source":"restore_rt:no-leave-key"}');
      FOR r IN SELECT * FROM public.shop_backup_tables() WHERE mode = 'RESTORE' LOOP
        PERFORM public.restore_stage(v_job2, r.table_name, 0,
                  COALESCE((SELECT jsonb_agg(CASE WHEN r.table_name = 'employees' THEN j - 'paid_leave_per_month' ELSE j END)
                              FROM _a WHERE tbl = r.table_name), '[]'::jsonb));
      END LOOP;
      PERFORM public.restore_apply(v_job2);
      RAISE EXCEPTION 'restore_rt: a file missing a NOT NULL column was restored';
    EXCEPTION WHEN not_null_violation THEN
      NULL;
    END;
    SELECT count(*) INTO v_n FROM public.employees WHERE tenant_id = t AND paid_leave_per_month IS NOT NULL;
    IF v_n <> 1 THEN RAISE EXCEPTION 'restore_rt: the failed restore left the shop changed'; END IF;
    ok := ok || 'missing NOT NULL key|OK: whole restore fails (not-null violation), shop untouched'::text;

    RAISE EXCEPTION 'restore_rt:rollback';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM <> 'restore_rt:rollback' THEN v_msg := SQLERRM; ELSE v_msg := NULL; END IF;
  END;

  INSERT INTO _restore_rt_results (check_name, outcome)
  SELECT split_part(y, '|', 1), split_part(y, '|', 2) FROM unnest(ok) AS y;
  IF v_msg IS NOT NULL THEN
    INSERT INTO _restore_rt_results (check_name, outcome) VALUES ('FAILED', v_msg);
  ELSIF cardinality(ok) <> 9 THEN
    INSERT INTO _restore_rt_results (check_name, outcome) VALUES ('FAILED', format('only %s of 9 checks reported', cardinality(ok)));
  END IF;
END $test$;

SELECT check_name, outcome FROM _restore_rt_results ORDER BY n;
