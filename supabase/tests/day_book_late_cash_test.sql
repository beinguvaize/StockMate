-- 20270316 against the cash account itself. Run by day_book_late_cash_local.sh on a local
-- copy; one transaction, rolled back. Made-up shop, days counted back from today.
--
-- The rule it proves, after every step: what a day expects in the drawer (its opening,
-- "Arrived after the close", and its own cash) is what the cash account says at the end of
-- that day. The account is added up here on its own, not by the functions of 20270316.
BEGIN;
SET LOCAL client_min_messages = notice;
CREATE SCHEMA t;
CREATE TABLE t.c (x uuid, u uuid, base date);
INSERT INTO t.c VALUES ('00000000-0000-4000-8000-0000000000b1', '00000000-0000-4000-8000-0000000000a1', CURRENT_DATE - 100);
CREATE FUNCTION t.x() RETURNS uuid LANGUAGE sql STABLE AS 'SELECT x FROM t.c';
CREATE FUNCTION t.u() RETURNS uuid LANGUAGE sql STABLE AS 'SELECT u FROM t.c';
CREATE FUNCTION t.d(n int) RETURNS date LANGUAGE sql STABLE AS 'SELECT base + n FROM t.c';
CREATE FUNCTION t.store() RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT 'c1a5b2d3-0000-4000-8000-0000000000c1'::uuid $$;
CREATE FUNCTION t.store2() RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT 'd7e1f004-0000-4000-8000-0000000000c2'::uuid $$;
CREATE FUNCTION t.alls() RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT '00000000-0000-0000-0000-000000000000'::uuid $$;

SET LOCAL session_replication_role = replica;
INSERT INTO tenants (id, name, plan, status) SELECT x, 'Test shop', 'PRO', 'ACTIVE' FROM t.c;
INSERT INTO users (id, tenant_id, roles, email, name) SELECT u, x, '{OWNER}', 'u', 'u' FROM t.c;
INSERT INTO accounts (id, tenant_id, name, type, is_default, created_at)
  SELECT v.id, x, v.id, v.ty, v.df, '2026-01-01'::timestamptz + v.n * interval '1 day'
    FROM t.c, (VALUES ('CASH1', 'CASH', true, 1), ('BANK1', 'BANK', false, 2), ('CASH2', 'CASH', false, 3), ('UPI1', 'UPI', false, 4), ('LOAN1', 'LOAN', false, 5)) v(id, ty, df, n);
INSERT INTO gl_accounts (id, tenant_id, code, name, type, category, normal_balance)
  SELECT gen_random_uuid(), x, v.c, v.c, v.ty, v.ty, CASE WHEN v.ty IN ('ASSET', 'EXPENSE') THEN 'DEBIT' ELSE 'CREDIT' END FROM t.c, (VALUES ('1000','ASSET'),('1100','ASSET'),('1200','ASSET'),('1250','ASSET'),('1300','ASSET'),('2000','LIABILITY'),('2200','LIABILITY'),('4000','REVENUE'),('5000','EXPENSE'),('5200','EXPENSE')) v(c, ty);
INSERT INTO inventory_locations (id, tenant_id, name, type) SELECT v.id, x, v.n, 'WAREHOUSE' FROM t.c, (VALUES (t.store(), 'Store'), (t.store2(), 'Store 2')) v(id, n);
INSERT INTO clients (id, tenant_id, name) SELECT 'CL', x, 'Customer' FROM t.c;
INSERT INTO suppliers (id, tenant_id, name) SELECT 'SU', x, 'Supplier' FROM t.c;
SET LOCAL session_replication_role = origin;
SELECT set_config('request.jwt.claim.sub', t.u()::text, true), set_config('request.jwt.claims', json_build_object('sub', t.u(), 'role', 'authenticated')::text, true);

CREATE FUNCTION t.is(what text, got anyelement, want anyelement) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF got IS DISTINCT FROM want THEN RAISE EXCEPTION 'FAIL %: got [%], wanted [%]', what, got, want; END IF; END $$;
-- the cash account at the end of a day, every row of it
CREATE FUNCTION t.account(p date, p_acc text DEFAULT 'CASH1') RETURNS numeric LANGUAGE sql AS $$
  SELECT COALESCE(sum(CASE direction WHEN 'IN' THEN amount ELSE -amount END), 0) FROM account_transactions
   WHERE tenant_id = t.x() AND account_id = p_acc AND date <= p $$;
-- a day as the apps add it up: [opening, late, own cash, expected]. A day with a row keeps its
-- saved opening; any other carries one over from the last closed day. late off = an app of today
CREATE FUNCTION t.page(p date, p_late boolean DEFAULT true, p_loc uuid DEFAULT t.alls()) RETURNS numeric[] LANGUAGE plpgsql AS $$
DECLARE a day_book; o numeric; l numeric; n numeric; g numeric;
BEGIN
  SELECT * INTO a FROM day_book WHERE tenant_id = t.x() AND location_id = p_loc AND is_closed AND deleted_at IS NULL AND date < p::text ORDER BY date DESC LIMIT 1;
  o := COALESCE(a.physical_cash, a.closing_balance, 0);
  l := CASE WHEN p_late THEN COALESCE(day_book_late_cash(t.x(), p, p_loc), 0) ELSE 0 END;
  SELECT COALESCE(sum(CASE direction WHEN 'IN' THEN amount ELSE -amount END) FILTER (WHERE date = p), 0),
         COALESCE(sum(CASE direction WHEN 'IN' THEN amount ELSE -amount END) FILTER (WHERE date < p), 0) INTO n, g
    FROM account_transactions WHERE tenant_id = t.x() AND account_id = 'CASH1' AND ref_type <> 'DAY_CLOSE_VARIANCE'
     AND date <= p AND date > COALESCE(a.date::date, '-infinity');
  SELECT opening_balance, 0 INTO o, g FROM day_book WHERE tenant_id = t.x() AND location_id = p_loc AND deleted_at IS NULL AND date = p::text
   UNION ALL SELECT o, g LIMIT 1;
  RETURN ARRAY[o + g, l, n, o + g + l + n];
END $$;
CREATE FUNCTION t.open(p date, p_amount numeric, p_seen text DEFAULT NULL) RETURNS void LANGUAGE sql AS $$
  SELECT save_day_book(t.x(), 'OPENING', p, gen_random_uuid()::text, p_opening => p_amount, p_seen => p_seen) $$;
-- a count, as both apps send it: with the opening and the expected cash on the page
CREATE FUNCTION t.count(p date, p_amount numeric) RETURNS void LANGUAGE sql AS $$
  SELECT save_day_book(t.x(), 'COUNT', p, gen_random_uuid()::text, p_opening => v[1], p_closing => v[4], p_physical => p_amount) FROM t.page(p) v $$;
CREATE FUNCTION t.close(p date, p_count numeric DEFAULT NULL, p_late boolean DEFAULT true, p_loc uuid DEFAULT t.alls()) RETURNS void LANGUAGE plpgsql AS $$
DECLARE s text; v numeric[];
BEGIN
  s := day_book_stamp(t.x(), p, p_loc);  v := t.page(p, p_late, p_loc);
  PERFORM save_day_book(t.x(), 'CLOSE', p, gen_random_uuid()::text, p_loc, p_opening => v[1], p_closing => v[4], p_physical => p_count, p_seen => s);
END $$;
CREATE FUNCTION t.total(p date, p_loc uuid DEFAULT t.alls()) RETURNS numeric LANGUAGE sql AS $$
  SELECT cash_book_total FROM day_book WHERE tenant_id = t.x() AND date = p::text AND location_id = p_loc $$;
-- what the day must show, and that it agrees with the account
CREATE FUNCTION t.shows(what text, p date, p_late numeric) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v numeric[] := t.page(p);
BEGIN
  PERFORM t.is(what || ': late', v[2], p_late);
  PERFORM t.is(what || ': expected is the cash account', v[4], t.account(p));
END $$;
CREATE FUNCTION t.bill(p_id text, p date, p_amount numeric, p_method text DEFAULT 'CASH', p_loc uuid DEFAULT NULL, p_client text DEFAULT NULL) RETURNS void LANGUAGE sql AS $$
  SELECT process_sale(p_id, p_client, '[]', p_amount, p_method, CASE p_method WHEN 'CREDIT' THEN 'PENDING' ELSE 'PAID' END, p::text, t.u(), p_loc, NULL, t.x()) $$;
CREATE FUNCTION t.spend(p_id text, p date, p_amount numeric, p_method text DEFAULT 'CASH', p_loc uuid DEFAULT NULL) RETURNS void LANGUAGE sql AS $$
  INSERT INTO expenses (id, tenant_id, date, category, amount, payment_method, location_id) VALUES (p_id, t.x(), p::text, 'Tea', p_amount, p_method, p_loc) $$;
CREATE FUNCTION t.buy(p_id text, p date, p_amount numeric, p_type text DEFAULT 'CASH') RETURNS void LANGUAGE sql AS $$
  INSERT INTO purchases (id, tenant_id, date, supplier_id, total_amount, paid_amount, payment_type, quantity, bill_id) VALUES (p_id, t.x(), p::text, 'SU', p_amount, CASE p_type WHEN 'CREDIT' THEN 0 ELSE p_amount END, p_type, 1, p_id) $$;
CREATE FUNCTION t.other(p_id text, p date, p_kind text, p_dir text, p_amount numeric, p_acc text DEFAULT 'CASH1', p_mode text DEFAULT NULL) RETURNS void LANGUAGE sql AS $$
  INSERT INTO account_transactions (id, tenant_id, account_id, date, direction, amount, mode, ref_type) VALUES (p_id, t.x(), p_acc, p, p_dir, p_amount, p_mode, p_kind) $$;

-- the shop: day 1 took 1,000, was counted 1,000 and closed
SELECT t.bill('B1', t.d(1), 1000), t.bill('B1C', t.d(1), 300, 'CREDIT', NULL, 'CL'), t.close(t.d(1), 1000);

-- ── 1. nothing late; the day's own close and its difference are never late
DO $$ BEGIN
  PERFORM t.shows('1. nothing late', t.d(2), 0);
  PERFORM t.bill('B2', t.d(2), 500);
  PERFORM t.close(t.d(2), 1450);                       -- 50 short
  PERFORM t.is('1. the difference is posted', t.account(t.d(2)), 1450::numeric);
  PERFORM t.shows('1. after a close 50 short', t.d(3), 0);
  PERFORM t.close(t.d(3));                             -- no count
  PERFORM t.shows('1. after a day with no count', t.d(4), 0);
  PERFORM t.close(t.d(4), 1460);                       -- 10 over, no money that day
  PERFORM t.shows('1. after 10 over', t.d(5), 0);
  PERFORM t.is('1. a day that is open holds no total', (SELECT count(*) FROM day_book WHERE NOT is_closed AND cash_book_total IS NOT NULL), 0::bigint);
  RAISE NOTICE 'ok 1  a close, its difference (short and over) and a day with no count leave nothing late';
END $$;
-- ── 2. each kind of late entry: days 4 and 5 are closed, day 6 shows it once, day 7 never.
-- A void leaves the bill's money in the cash book (giving it back is an entry of its own), so it
-- changes no day's cash; deleting the bill takes the money out.
DO $$
DECLARE k text; w numeric; n int := 0; cnt boolean;
BEGIN
  FOR k, w IN SELECT * FROM (VALUES ('bill', 200), ('bill by UPI', 0), ('bill on credit', 0), ('purchase', -70), ('purchase on credit', 0), ('expense', -30), ('void', 0), ('bill deleted', -1000), ('edit', -400), ('collection taken back', -20),
      ('edit to UPI', -1000), ('receipt', 150), ('supplier paid', -60), ('refund', -25), ('expense changed', -5), ('expense deleted', 40), ('purchase deleted', 90), ('receipt deleted', -80),
      ('transfer to the bank', -500), ('bank to UPI', 0), ('loan payment', -110), ('by hand', 12.5), ('advance', -45), ('advance by UPI', 0), ('advance back', 45), ('moved to an open day', -35),
      ('two that cancel', 0), ('0.1 three times', 0.3)) v(a, b) LOOP
    FOREACH cnt IN ARRAY ARRAY[false, true] LOOP
      n := n + 1;
      BEGIN
        PERFORM t.spend('Z1', t.d(4), 40);  PERFORM t.buy('Z2', t.d(4), 90);  PERFORM t.spend('Z4', t.d(4), 20);
        INSERT INTO client_payments (id, tenant_id, client_id, date, amount, payment_method) VALUES ('Z3', t.x(), 'CL', t.d(4)::text, 80, 'CASH');
        PERFORM t.bill('Z5', t.d(4), 35);
        -- those five are late themselves: day 5 shows them and is closed, so what follows is late for day 6
        PERFORM t.close(t.d(5), NULL);
        PERFORM t.shows('2. before ' || k, t.d(6), 0);
        CASE k
          WHEN 'bill' THEN PERFORM t.bill('L', t.d(4), 200);
          WHEN 'bill by UPI' THEN PERFORM t.bill('L', t.d(4), 200, 'UPI');
          WHEN 'bill on credit' THEN PERFORM t.bill('L', t.d(4), 200, 'CREDIT', NULL, 'CL');
          WHEN 'purchase' THEN PERFORM t.buy('L', t.d(4), 70);
          WHEN 'purchase on credit' THEN PERFORM t.buy('L', t.d(4), 70, 'CREDIT');
          WHEN 'expense' THEN PERFORM t.spend('L', t.d(4), 30);
          WHEN 'void' THEN PERFORM void_sale('B1', 'mistake', t.u());
          WHEN 'bill deleted' THEN PERFORM delete_sale('B1', t.x(), t.u());
          WHEN 'edit' THEN UPDATE sales SET "totalAmount" = 600, "paidAmount" = 600 WHERE id = 'B1';
          WHEN 'edit to UPI' THEN UPDATE sales SET "paymentMethod" = 'UPI' WHERE id = 'B1';
          WHEN 'receipt' THEN PERFORM settle_client_payment('L', t.x(), 'CL', 150, t.d(4), 'CASH');
          WHEN 'supplier paid' THEN INSERT INTO supplier_payments (id, tenant_id, supplier_id, date, amount, payment_method) VALUES ('L', t.x(), 'SU', t.d(4), 60, 'CASH');
          WHEN 'refund' THEN INSERT INTO client_refunds (id, tenant_id, client_id, date, amount, method) VALUES ('L', t.x(), 'CL', t.d(4), 25, 'CASH');
          WHEN 'expense changed' THEN UPDATE expenses SET amount = 25 WHERE id = 'Z4';
          WHEN 'expense deleted' THEN UPDATE expenses SET deleted_at = now() WHERE id = 'Z1';
          WHEN 'purchase deleted' THEN PERFORM delete_purchase(t.x(), 'Z2');
          WHEN 'receipt deleted' THEN UPDATE client_payments SET deleted_at = now() WHERE id = 'Z3';
          WHEN 'transfer to the bank' THEN PERFORM t.other('L', t.d(4), 'TRANSFER', 'OUT', 500), t.other('M', t.d(4), 'TRANSFER', 'IN', 500, 'BANK1');
          WHEN 'bank to UPI' THEN PERFORM t.other('L', t.d(4), 'TRANSFER', 'OUT', 500, 'BANK1'), t.other('M', t.d(4), 'TRANSFER', 'IN', 500, 'UPI1');
          WHEN 'loan payment' THEN PERFORM set_config('app.loan_emi', 'on', true);  -- as pay_loan_emi writes it (20270220)
            PERFORM t.other('L', t.d(4), 'LOAN_EMI', 'OUT', 110, 'CASH1', 'BANK'), set_config('app.loan_emi', '', true);
          WHEN 'collection taken back' THEN INSERT INTO account_transactions (id, tenant_id, account_id, date, direction, amount, mode, ref_type, ref_id, note)
            VALUES ('L', t.x(), 'CASH1', t.d(4), 'OUT', 20, 'CASH', 'SALE', 'B1', 'Collection reversed');
          WHEN 'by hand' THEN PERFORM t.other('L', t.d(4), 'MANUAL', 'IN', 12.5);
          WHEN 'advance' THEN PERFORM t.other('L', t.d(4), 'STAFF_ADVANCE', 'OUT', 45, 'CASH1', 'CASH');
          WHEN 'advance by UPI' THEN PERFORM t.other('L', t.d(4), 'STAFF_ADVANCE', 'OUT', 45, 'UPI1', 'UPI');
          WHEN 'advance back' THEN PERFORM t.other('L', t.d(4), 'STAFF_ADVANCE', 'IN', 45, 'CASH1', 'CASH');
          WHEN 'moved to an open day' THEN UPDATE sales SET date = t.d(6)::text WHERE id = 'Z5';
          WHEN 'two that cancel' THEN PERFORM t.bill('L', t.d(4), 60), t.spend('M', t.d(4), 60);
          WHEN '0.1 three times' THEN PERFORM t.bill('L', t.d(4), 0.1), t.bill('M', t.d(4), 0.1), t.bill('N', t.d(4), 0.1);
        END CASE;
        PERFORM t.shows('2. ' || k, t.d(6), w);
        PERFORM t.shows('2. ' || k || ', carried over an open day', t.d(8), w);
        PERFORM t.close(t.d(6), CASE WHEN cnt THEN 777 END);
        IF cnt THEN PERFORM t.is('2. ' || k || ': book and drawer after the count', t.account(t.d(6)), 777::numeric); END IF;
        PERFORM t.shows('2. ' || k || ', never again', t.d(7), 0);
        PERFORM t.close(t.d(7));
        PERFORM t.shows('2. ' || k || ', nor a day later', t.d(8), 0);
        PERFORM t.bill('L2', t.d(3), 3);     -- later still: the next open day's, not the closed one's
        PERFORM t.is('2. ' || k || ', the closed day keeps its own', day_book_late_cash(t.x(), t.d(6)), w);
        PERFORM t.is('2. ' || k || ', as saved', (SELECT late_cash FROM day_book WHERE tenant_id = t.x() AND date = t.d(6)::text), w);
        PERFORM t.shows('2. ' || k || ', and another', t.d(8), 3);
        RAISE EXCEPTION 'taken back';
      EXCEPTION WHEN raise_exception THEN IF SQLERRM <> 'taken back' THEN RAISE; END IF;
      END;
    END LOOP;
  END LOOP;
  RAISE NOTICE 'ok 2  % runs, 28 kinds of late entry, the next day counted or not: shown once, and every day is the cash account', n;
END $$;
-- ── 3. several closed days, and entries for the first of them, before and after each close
DO $$ BEGIN
  PERFORM t.close(t.d(5)), t.close(t.d(6), 1400), t.close(t.d(7));
  PERFORM t.bill('M1', t.d(1), 90);
  PERFORM t.shows('3. four days closed since', t.d(8), 90);
  PERFORM t.spend('M2', t.d(5), 15), t.bill('M3', t.d(7), 7);
  PERFORM t.shows('3. and two more days', t.d(8), 82);
  PERFORM t.close(t.d(8), 1480);
  PERFORM t.shows('3. once', t.d(9), 0);
  PERFORM t.bill('M4', t.d(1), 11);
  PERFORM t.shows('3. a new one', t.d(9), 11);
  PERFORM t.close(t.d(9));
  PERFORM t.shows('3. once more', t.d(10), 0);
  -- a day closed after a later one: the later count stands, and the earlier difference is no late money
  BEGIN
    PERFORM t.bill('M5', t.d(11), 100), t.close(t.d(12), 1500), t.close(t.d(11), (t.page(t.d(11)))[4] + 30);
    PERFORM t.is('3. an earlier day closed after a later one', t.page(t.d(13)), ARRAY[1500, 0, 0, 1500]::numeric[]);
    RAISE EXCEPTION 'taken back';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM <> 'taken back' THEN RAISE; END IF;
  END;
  PERFORM t.close(t.d(12), 1500);
  RAISE NOTICE 'ok 3  late entries for the first of several closed days show in the next open day only; an earlier day closed afterwards leaves nothing late';
END $$;
-- ── 4. opened again by support, and removed
DO $$ DECLARE c numeric; BEGIN
  UPDATE day_book SET deleted_at = now() WHERE tenant_id = t.x() AND date = t.d(12)::text;
  DELETE FROM account_transactions WHERE tenant_id = t.x() AND ref_type = 'DAY_CLOSE_VARIANCE' AND date = t.d(12);
  PERFORM t.bill('R1', t.d(12), 21);
  PERFORM t.open(t.d(12), (t.page(t.d(12)))[1]);
  PERFORM t.is('4. an open day again: no total', (SELECT cash_book_total IS NULL AND late_cash IS NULL FROM day_book WHERE tenant_id = t.x() AND date = t.d(12)::text), true);
  PERFORM t.close(t.d(12), 1510);
  PERFORM t.shows('4. closed a second time', t.d(13), 0);
  UPDATE day_book SET is_closed = false WHERE tenant_id = t.x() AND date = t.d(12)::text;
  DELETE FROM account_transactions WHERE tenant_id = t.x() AND ref_type = 'DAY_CLOSE_VARIANCE' AND date = t.d(12);
  PERFORM t.bill('R2', t.d(12), 4);
  PERFORM t.close(t.d(12), 1520);
  PERFORM t.shows('4. closed a third time', t.d(13), 0);
  PERFORM t.bill('R3', t.d(12), 5);
  PERFORM t.shows('4. and late after that', t.d(13), 5);
  PERFORM t.close(t.d(13));
  RAISE NOTICE 'ok 4  a day opened again and closed twice more has the total of its last close';
END $$;
-- ── 5. a store's day beside the day of all stores
DO $$ DECLARE s uuid := t.store(); BEGIN
  PERFORM t.bill('S1', t.d(14), 100, 'CASH', s), t.bill('S2', t.d(14), 40, 'CASH', t.store2());
  PERFORM t.close(t.d(14)), t.close(t.d(14), NULL, true, s);
  PERFORM t.is('5. the store: its own bills and expenses, and what carries no store', t.total(t.d(14)) - t.total(t.d(14), s),
    (SELECT sum(CASE direction WHEN 'IN' THEN amount ELSE -amount END) FROM account_transactions x WHERE tenant_id = t.x() AND date <= t.d(14) AND account_id = 'CASH1'
       AND (ref_type = 'SALE' AND location_id IS DISTINCT FROM s
            OR ref_type = 'EXPENSE' AND (SELECT location_id FROM expenses WHERE id = x.ref_id) IS DISTINCT FROM s)));
  PERFORM t.bill('S3', t.d(14), 30, 'CASH', s), t.bill('S4', t.d(14), 9, 'CASH', t.store2()), t.spend('S5', t.d(14), 2, 'CASH', s), t.spend('S6', t.d(14), 1, 'CASH', t.store2()), t.buy('S7', t.d(14), 5);
  PERFORM t.is('5. late for the store', day_book_late_cash(t.x(), t.d(15), s), 23::numeric);
  PERFORM t.shows('5. late for all stores', t.d(15), 31);
  PERFORM t.close(t.d(15));
  PERFORM t.shows('5. all stores closed', t.d(16), 0);
  PERFORM t.is('5. the store''s own is still to come', day_book_late_cash(t.x(), t.d(16), s), 23::numeric);
  PERFORM t.is('5. a store never closed before', day_book_late_cash(t.x(), t.d(13), s), NULL::numeric);
  RAISE NOTICE 'ok 5  a store''s day and the day of all stores each have their own total and their own late money';
END $$;
-- ── 6. two cash accounts; another default after the close
DO $$ BEGIN
  PERFORM t.other('T1', t.d(15), 'MANUAL', 'IN', 1000, 'CASH2'), t.other('T2', t.d(15), 'TRANSFER', 'OUT', 50), t.other('T3', t.d(15), 'TRANSFER', 'IN', 50, 'CASH2');
  PERFORM t.shows('6. cash put in the second cash account', t.d(16), -50);
  PERFORM t.close(t.d(16));
  PERFORM t.is('6. the account is remembered', (SELECT cash_book_account_id FROM day_book WHERE tenant_id = t.x() AND date = t.d(16)::text AND location_id = t.alls()), 'CASH1');
  UPDATE accounts SET is_default = (id = 'CASH2') WHERE tenant_id = t.x();
  PERFORM t.is('6. another default is not late money', day_book_late_cash(t.x(), t.d(17)), 0::numeric);
  PERFORM t.other('T4', t.d(16), 'MANUAL', 'OUT', 8), t.other('T5', t.d(16), 'MANUAL', 'OUT', 500, 'CASH2');
  PERFORM t.is('6. late money of the drawer the day had', day_book_late_cash(t.x(), t.d(17)), -8::numeric);
  UPDATE accounts SET deleted_at = now() WHERE id = 'CASH1';
  PERFORM t.is('6. its account deleted', day_book_late_cash(t.x(), t.d(17)), -8::numeric);
  UPDATE accounts SET is_default = (id = 'CASH1'), deleted_at = NULL WHERE tenant_id = t.x();
  PERFORM t.close(t.d(17));
  RAISE NOTICE 'ok 6  only the drawer''s account counts; a new default cash account or a deleted one makes nothing late';
END $$;
-- ── 7. apps of today. The web closes through save_day_book and shows no late line; the phone writes the table
DO $$ DECLARE s text; BEGIN
  PERFORM t.bill('O1', t.d(17), 60);
  PERFORM t.close(t.d(18), NULL, false);
  PERFORM t.is('7. an older web closes, and nothing is late after it', day_book_late_cash(t.x(), t.d(19)), 0::numeric);
  PERFORM t.is('7. closed at what it showed', (SELECT closing_balance FROM day_book WHERE tenant_id = t.x() AND date = t.d(18)::text), t.account(t.d(18)) - 60);
END $$;
SET LOCAL ROLE authenticated;
INSERT INTO day_book (id, tenant_id, date, location_id, opening_balance, closing_balance, is_closed, closed_at)
  SELECT 'phone', current_tenant_id(), (CURRENT_DATE - 100 + 19)::text, '00000000-0000-0000-0000-000000000000', 5, 5, true, now()
  ON CONFLICT (tenant_id, date, location_id) DO UPDATE SET is_closed = true;
RESET ROLE;
DO $$ DECLARE s text; BEGIN
  PERFORM t.bill('O2', t.d(19), 60);
  PERFORM t.is('7. an older phone''s close has no total', day_book_late_cash(t.x(), t.d(20)), NULL::numeric);
  PERFORM t.close(t.d(20));
  -- the stamp: what it must notice, and what it must not
  s := day_book_stamp(t.x(), t.d(21));
  PERFORM t.other('P1', t.d(21), 'TRANSFER', 'OUT', 5, 'BANK1'), t.other('P2', t.d(21), 'TRANSFER', 'IN', 5, 'UPI1'), t.bill('P3', t.d(22), 5), t.bill('P3U', t.d(20), 5, 'UPI'), t.spend('P3E', t.d(20), 5, 'UPI');
  UPDATE account_transactions SET note = 'x' WHERE id = 'P1';
  PERFORM t.is('7. other money: the same stamp', day_book_stamp(t.x(), t.d(21)), s);
  PERFORM t.other('P4', t.d(21), 'TRANSFER', 'OUT', 5);
  PERFORM t.is('7. a transfer out of the drawer is noticed', day_book_stamp(t.x(), t.d(21)) <> s, true);  s := day_book_stamp(t.x(), t.d(21));
  PERFORM t.bill('P5', t.d(20), 5);
  PERFORM t.is('7. late money is noticed', day_book_stamp(t.x(), t.d(21)) <> s, true);  s := day_book_stamp(t.x(), t.d(21));
  PERFORM t.buy('P6', t.d(21), 50, 'CREDIT');  s := day_book_stamp(t.x(), t.d(21));
  UPDATE purchases SET paid_amount = 20 WHERE id = 'P6';
  PERFORM t.is('7. a part paid now is noticed', day_book_stamp(t.x(), t.d(21)) <> s, EXISTS (SELECT 1 FROM account_transactions WHERE ref_id = 'P6'));
  s := day_book_stamp(t.x(), t.d(21));
  UPDATE purchases SET date = date WHERE id = 'P6';
  PERFORM t.is('7. a purchase saved again with the same figures is not', day_book_stamp(t.x(), t.d(21)), s);
  RAISE NOTICE 'ok 7  an older web closes as today; after an older phone''s close there is no late figure; the stamp sees the drawer''s cash and late money, and nothing of the bank''s';
END $$;
-- ── 8. who may ask
DO $$ BEGIN
  PERFORM t.is('8. rights', (SELECT string_agg(f || ' ' || has_function_privilege('anon', f, 'EXECUTE')::text || ' ' || has_function_privilege('authenticated', f, 'EXECUTE')::text, ', ' ORDER BY f)
    FROM unnest(ARRAY['day_book_drawer(uuid)', 'day_book_cash_total(uuid,date,date,uuid,text)', 'day_book_late_cash(uuid,date,uuid,boolean)', 'day_book_stamp(uuid,date,uuid,boolean)']) f),
    'day_book_cash_total(uuid,date,date,uuid,text) false false, day_book_drawer(uuid) false false, day_book_late_cash(uuid,date,uuid,boolean) false true, day_book_stamp(uuid,date,uuid,boolean) false true');
  BEGIN
    PERFORM day_book_late_cash('00000000-0000-4000-8000-0000000000b2', CURRENT_DATE);
    RAISE EXCEPTION 'FAIL 8: another shop''s late money was given';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  RAISE NOTICE 'ok 8  the two inner functions are closed to apps; another shop is refused';
END $$;
-- ── 9. by chance: 40 shops of 25 days, late entries of every kind, counts or none; the day opened with the
-- cash carried over, with an amount typed in (also twice), or by a count alone, in between the entries.
-- An amount typed in is not posted anywhere, so from then on the drawer is off the account by what it
-- was off at that moment (off), and by nothing else.
DO $$
DECLARE i int; d int; n int; k int; w date; amt numeric; id text; late int := 0; checked int := 0; v numeric[]; seen numeric; anyid text; off numeric; g numeric; typed int := 0; offered int := 0; counted int := 0;
BEGIN
  PERFORM setseed(0.316);
  FOR i IN 1..40 LOOP
    DELETE FROM account_transactions WHERE tenant_id = t.x();
    SET LOCAL session_replication_role = replica;
    DELETE FROM day_book WHERE tenant_id = t.x();  DELETE FROM sales WHERE tenant_id = t.x();  DELETE FROM purchases WHERE tenant_id = t.x();  DELETE FROM expenses WHERE tenant_id = t.x();
    SET LOCAL session_replication_role = origin;
    off := 0;
    FOR d IN 31..55 LOOP
      g := off;       -- a day nobody opens goes on from the last closed one
      FOR n IN 1..1 + floor(random() * 5)::int LOOP
        w := t.d(d - CASE WHEN random() < 0.5 THEN floor(random() * 5)::int ELSE 0 END);
        amt := 1 + round((random() * 500)::numeric, 2);  id := format('X%s-%s-%s', i, d, n);
        k := floor(random() * 8)::int;
        anyid := NULL;
        IF k = 0 THEN PERFORM t.bill(id, w, amt);
        ELSIF k = 1 THEN PERFORM t.spend(id, w, amt);
        ELSIF k = 2 THEN PERFORM t.buy(id, w, amt);
        ELSIF k = 3 THEN PERFORM t.other(id, w, 'TRANSFER', CASE WHEN random() < 0.5 THEN 'IN' ELSE 'OUT' END, amt);
        ELSIF k = 4 THEN SELECT s.id INTO anyid FROM sales s WHERE tenant_id = t.x() AND voided_at IS NULL ORDER BY random() LIMIT 1;
          IF anyid IS NOT NULL THEN PERFORM void_sale(anyid, 'x', t.u()); END IF;
        ELSIF k = 5 THEN
          BEGIN
            UPDATE sales SET "totalAmount" = amt, "paidAmount" = amt WHERE sales.id = (SELECT s.id FROM sales s WHERE tenant_id = t.x() AND voided_at IS NULL ORDER BY random() LIMIT 1);
          EXCEPTION WHEN raise_exception THEN      -- 20270229, when it is there: paid cannot go below what was collected later
            IF SQLERRM NOT LIKE 'PAID_BELOW_COLLECTED%' THEN RAISE; END IF;
          END;
        ELSIF k = 6 THEN UPDATE expenses SET deleted_at = now() WHERE expenses.id = (SELECT e.id FROM expenses e WHERE tenant_id = t.x() AND deleted_at IS NULL ORDER BY random() LIMIT 1);
        ELSE UPDATE purchases SET total_amount = amt, paid_amount = amt WHERE purchases.id = (SELECT p.id FROM purchases p WHERE tenant_id = t.x() ORDER BY random() LIMIT 1);
        END IF;
        k := floor(random() * 14)::int;
        IF k < 2 THEN         -- twice on one day as well
          seen := round((random() * 3000 - 500)::numeric, 2);
          PERFORM t.open(t.d(d), seen);
          g := seen - t.account(t.d(d - 1));  typed := typed + 1;
        ELSIF k = 2 AND NOT EXISTS (SELECT 1 FROM day_book WHERE tenant_id = t.x() AND date = t.d(d)::text) THEN
          PERFORM t.open(t.d(d), (t.page(t.d(d)))[1], CASE WHEN random() < 0.5 THEN day_book_stamp(t.x(), t.d(d)) END);  offered := offered + 1;
        ELSIF k = 3 THEN
          PERFORM t.count(t.d(d), 5);  counted := counted + 1;
        END IF;
      END LOOP;
      v := t.page(t.d(d));
      PERFORM t.is(format('9. shop %s day %s', i, d), v[4], t.account(t.d(d)) + g);
      checked := checked + 1;  IF v[2] <> 0 THEN late := late + 1; END IF;
      IF random() < 0.8 THEN
        PERFORM t.close(t.d(d), CASE WHEN random() < 0.5 THEN round(v[4] + (random() * 40 - 20)::numeric, 2) END);
        off := g;
        PERFORM t.is(format('9. shop %s, after day %s', i, d), COALESCE(day_book_late_cash(t.x(), t.d(d + 1)), 0), 0::numeric);
      END IF;
    END LOOP;
  END LOOP;
  IF late < 200 OR least(typed, offered, counted) < 100 THEN RAISE EXCEPTION 'FAIL 9: only % of % days had late money, % % %', late, checked, typed, offered, counted; END IF;
  RAISE NOTICE 'ok 9  % days by chance, % of them with late money, % openings typed, % carried over, % counts: each expects what the cash account says', checked, late, typed, offered, counted;
  RAISE EXCEPTION 'taken back';
EXCEPTION WHEN raise_exception THEN IF SQLERRM <> 'taken back' THEN RAISE; END IF;
END $$;
-- ── 10. a day that has its opening saved. Day 61 is closed at 1,000 in an empty shop
DO $$
DECLARE c text; s text; n int := 0; o numeric;
BEGIN
  FOREACH c IN ARRAY ARRAY['typed after', 'typed before', 'typed twice', 'offered', 'offered, then typed', 'count alone', 'count after typed', 'not closed between, opened', 'not closed between, counted',
      'offline cash counted', 'two late', 'phone 1.7.53 opens', 'phone 1.7.53 changes the opening', 'phone 1.7.53 closes', 'opened before the day before is closed', 'page is old', 'page is old, opened elsewhere', 'opened again by support', 'a year'] LOOP
    n := n + 1;
    BEGIN
      SET LOCAL session_replication_role = replica;
      DELETE FROM day_book WHERE tenant_id = t.x();  DELETE FROM account_transactions WHERE tenant_id = t.x();
      SET LOCAL session_replication_role = origin;
      PERFORM t.bill('O', t.d(61), 1000), t.close(t.d(61), 1000);
      CASE c
        WHEN 'typed after' THEN                      -- the Tester's first: 200 came late, and the 1,200 is counted
          PERFORM t.bill('L', t.d(61), 200), t.open(t.d(62), 1200);
          PERFORM t.is(c, t.page(t.d(62)), ARRAY[1200, 0, 0, 1200]::numeric[]);
          PERFORM t.close(t.d(62), 1200);
          PERFORM t.is(c || ': nothing posted', (SELECT count(*) FROM account_transactions WHERE tenant_id = t.x() AND ref_type = 'DAY_CLOSE_VARIANCE'), 0::bigint);
          PERFORM t.shows(c || ', next day', t.d(63), 0);
        WHEN 'typed before' THEN
          PERFORM t.open(t.d(62), 990), t.bill('L', t.d(61), 200);
          PERFORM t.is(c, t.page(t.d(62)), ARRAY[990, 200, 0, 1190]::numeric[]);
          PERFORM t.close(t.d(62));
          PERFORM t.is(c || ', next day', t.page(t.d(63)), ARRAY[1190, 0, 0, 1190]::numeric[]);
        WHEN 'typed twice' THEN
          PERFORM t.open(t.d(62), 990), t.bill('L', t.d(61), 200), t.open(t.d(62), 1190);
          PERFORM t.is(c, t.page(t.d(62)), ARRAY[1190, 0, 0, 1190]::numeric[]);
          PERFORM t.bill('M', t.d(61), 5);
          PERFORM t.is(c || ', and more', t.page(t.d(62)), ARRAY[1190, 5, 0, 1195]::numeric[]);
          PERFORM t.open(t.d(62), 1190);
          PERFORM t.is(c || ', the same again: it has it now', t.page(t.d(62)), ARRAY[1190, 0, 0, 1190]::numeric[]);
        WHEN 'offered' THEN                          -- the cash carried over has not got it: its own line stays
          PERFORM t.bill('L', t.d(61), 200), t.open(t.d(62), 1000);
          PERFORM t.shows(c, t.d(62), 200);
          PERFORM t.open(t.d(62), 1000);
          PERFORM t.shows(c || ' twice', t.d(62), 200);
          PERFORM t.close(t.d(62));
          PERFORM t.shows(c || ', next day', t.d(63), 0);
        WHEN 'offered, then typed' THEN
          PERFORM t.bill('L', t.d(61), 200), t.open(t.d(62), 1000), t.open(t.d(62), 1200);
          PERFORM t.shows(c, t.d(62), 0);
        WHEN 'count alone' THEN
          PERFORM t.bill('L', t.d(61), 200), t.count(t.d(62), 1200);
          PERFORM t.shows(c, t.d(62), 200);
          PERFORM t.is(c || ': no difference', (SELECT variance FROM day_book WHERE tenant_id = t.x() AND date = t.d(62)::text), 0::numeric);
          PERFORM t.bill('M', t.d(61), 7), t.count(t.d(62), 1207);
          PERFORM t.shows(c || ' twice', t.d(62), 207);
          PERFORM t.close(t.d(62), 1207);
          PERFORM t.shows(c || ', next day', t.d(63), 0);
        WHEN 'count after typed' THEN                -- a count does not touch what the opening has
          PERFORM t.bill('L', t.d(61), 200), t.open(t.d(62), 1200), t.bill('M', t.d(61), 7), t.count(t.d(62), 1207);
          PERFORM t.shows(c, t.d(62), 7);
        WHEN 'not closed between, opened' THEN       -- the Tester's second
          PERFORM t.bill('B', t.d(62), 100), t.open(t.d(63), (t.page(t.d(63)))[1]), t.bill('L', t.d(62), 200);
          PERFORM t.is(c, t.page(t.d(63)), ARRAY[1100, 200, 0, 1300]::numeric[]);
          PERFORM t.close(t.d(63));
          PERFORM t.shows(c || ', next day', t.d(64), 0);
        WHEN 'not closed between, counted' THEN
          PERFORM t.bill('B', t.d(62), 100), t.count(t.d(63), 1100), t.bill('L', t.d(62), 200);
          PERFORM t.is(c, t.page(t.d(63)), ARRAY[1100, 200, 0, 1300]::numeric[]);
          PERFORM t.close(t.d(63), 1300);
          PERFORM t.shows(c || ', next day', t.d(64), 0);
        WHEN 'offline cash counted' THEN             -- + 200 is posted, then the bill: the next count takes the + 200 back
          PERFORM t.close(t.d(62), 1200), t.bill('L', t.d(62), 200), t.open(t.d(63), 1200);
          PERFORM t.shows(c, t.d(63), 200);
          PERFORM t.close(t.d(63), 1200);
          PERFORM t.is(c || ': the two differences', (SELECT string_agg(direction || ' ' || amount::float8, ', ' ORDER BY date) FROM account_transactions WHERE tenant_id = t.x() AND ref_type = 'DAY_CLOSE_VARIANCE'), 'IN 200, OUT 200');
          PERFORM t.is(c || ': drawer and account', t.account(t.d(63)), 1200::numeric);
          PERFORM t.shows(c || ', next day', t.d(64), 0);
        WHEN 'two late' THEN                         -- one before and one after the opening
          PERFORM t.bill('L', t.d(61), 200), t.open(t.d(62), 1000), t.bill('M', t.d(61), 30), t.spend('N', t.d(60), 10);
          PERFORM t.shows(c, t.d(62), 220);
        WHEN 'phone 1.7.53 opens' THEN               -- it writes the table: no late figure, as today
          INSERT INTO day_book (id, tenant_id, date, location_id, opening_balance) VALUES ('P', t.x(), t.d(62)::text, t.alls(), 1000);
          PERFORM t.bill('L', t.d(61), 200);
          PERFORM t.is(c, day_book_late_cash(t.x(), t.d(62)), NULL::numeric);
          PERFORM t.close(t.d(62));
          PERFORM t.is(c || ', closed on the web', t.page(t.d(63)), ARRAY[1000, 0, 0, 1000]::numeric[]);
          PERFORM t.bill('M', t.d(62), 3);
          PERFORM t.is(c || ', and late after that', t.page(t.d(63)), ARRAY[1000, 3, 0, 1003]::numeric[]);
        WHEN 'phone 1.7.53 changes the opening' THEN -- 1,200 with the late 200 in it, which nobody can tell: no line
          PERFORM t.bill('L', t.d(61), 200), t.open(t.d(62), 1000);
          UPDATE day_book SET opening_balance = 1200 WHERE tenant_id = t.x() AND date = t.d(62)::text;
          PERFORM t.is(c, t.page(t.d(62)), ARRAY[1200, 0, 0, 1200]::numeric[]);
          PERFORM t.is(c || ': none', day_book_late_cash(t.x(), t.d(62)), NULL::numeric);
        WHEN 'phone 1.7.53 closes' THEN
          PERFORM t.open(t.d(62), 1000);
          UPDATE day_book SET is_closed = true, closing_balance = 1000, closed_at = now() WHERE tenant_id = t.x() AND date = t.d(62)::text;
          PERFORM t.bill('L', t.d(61), 200);
          PERFORM t.is(c, day_book_late_cash(t.x(), t.d(63)), NULL::numeric);
        WHEN 'opened before the day before is closed' THEN   -- both days have it: each is right at its own end
          PERFORM t.open(t.d(63), 1000), t.bill('L', t.d(62), 200), t.close(t.d(62));
          PERFORM t.shows(c, t.d(63), 200);
          PERFORM t.close(t.d(63));
          PERFORM t.shows(c || ', next day', t.d(64), 0);
        WHEN 'page is old' THEN                      -- the offered cash is from before another entry
          PERFORM t.bill('B', t.d(62), 100);  s := day_book_stamp(t.x(), t.d(63));  o := (t.page(t.d(63)))[1];  PERFORM t.bill('L', t.d(62), 200);
          BEGIN PERFORM t.open(t.d(63), o, s);  RAISE EXCEPTION 'FAIL %: saved', c;
          EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE 'The day changed since%' THEN RAISE; END IF; END;
          PERFORM t.is(c || ': no row', (SELECT count(*) FROM day_book WHERE tenant_id = t.x() AND date = t.d(63)::text), 0::bigint);
          PERFORM t.open(t.d(63), (t.page(t.d(63)))[1], day_book_stamp(t.x(), t.d(63)));
          PERFORM t.shows(c || ', read again', t.d(63), 0);
        WHEN 'page is old, opened elsewhere' THEN    -- two devices offer 1,000; one saves it, a bill comes, then the other presses
          s := day_book_stamp(t.x(), t.d(63));
          PERFORM t.open(t.d(63), 1000, s), t.bill('L', t.d(62), 200);
          BEGIN PERFORM t.open(t.d(63), 1000, s);  RAISE EXCEPTION 'FAIL %: saved', c;
          EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE 'The day changed since%' THEN RAISE; END IF; END;
          PERFORM t.is(c, t.page(t.d(63)), ARRAY[1000, 200, 0, 1200]::numeric[]);
          PERFORM t.open(t.d(63), 1200, day_book_stamp(t.x(), t.d(63)));
          PERFORM t.is(c || ', read again and counted', t.page(t.d(63)), ARRAY[1200, 0, 0, 1200]::numeric[]);
        WHEN 'opened again by support' THEN
          PERFORM t.bill('L', t.d(61), 200), t.close(t.d(62));
          UPDATE day_book SET is_closed = false WHERE tenant_id = t.x() AND date = t.d(62)::text;
          PERFORM t.bill('M', t.d(61), 4);
          PERFORM t.shows(c, t.d(62), 204);
          PERFORM t.close(t.d(62));
          PERFORM t.shows(c || ', next day', t.d(63), 0);
        WHEN 'a year' THEN
          PERFORM t.spend('L', t.d(61) - 366, 10), t.spend('M', t.d(61) - 367, 1000);
          PERFORM t.is(c, day_book_late_cash(t.x(), t.d(62)), -10::numeric);
      END CASE;
      RAISE EXCEPTION 'taken back';
    EXCEPTION WHEN raise_exception THEN IF SQLERRM <> 'taken back' THEN RAISE; END IF;
    END;
  END LOOP;
  RAISE NOTICE 'ok 10  % ways a day gets its opening: late cash a counted opening has is not added again, any other is never lost', n;
END $$;
-- ── 11. a backup restored: with the columns, and one from before them. Last, for the restore
-- switches the cash-book triggers off until the transaction ends
DO $$ DECLARE f jsonb := '{}'; r record; j uuid; was text; l numeric; k int; BEGIN
  PERFORM t.close(t.d(61)), t.open(t.d(62), 5000), t.bill('Q1', t.d(61), 17);
  l := day_book_late_cash(t.x(), t.d(62));
  PERFORM t.is('11. late before', l, 17::numeric);
  SELECT md5(string_agg(d::text, '|' ORDER BY id)) INTO was FROM day_book d WHERE tenant_id = t.x();
  FOR r IN SELECT * FROM shop_backup_tables() LOOP f := f || jsonb_build_object(r.table_name, export_shop_table(t.x(), r.table_name, 0, 5000)); END LOOP;
  FOR k IN 1..2 LOOP
    PERFORM t.bill('Q2' || k, t.d(61), 1000);
    IF k = 2 THEN f := jsonb_set(f, '{day_book}', (SELECT jsonb_agg(e - 'cash_book_total' - 'cash_book_before' - 'cash_book_opening' - 'cash_book_account_id' - 'late_cash') FROM jsonb_array_elements(f -> 'day_book') e)); END IF;
    j := restore_begin(t.x());
    PERFORM restore_stage(j, key, 0, value) FROM jsonb_each(f);
    PERFORM restore_apply(j);
    IF k = 1 THEN
      PERFORM t.is('11. every day as it was', (SELECT md5(string_agg(d::text, '|' ORDER BY id)) FROM day_book d WHERE tenant_id = t.x()), was);
      PERFORM t.is('11. the same late money', day_book_late_cash(t.x(), t.d(62)), l);
    ELSE
      PERFORM t.is('11. an older backup: empty', (SELECT count(*) FROM day_book WHERE tenant_id = t.x() AND (cash_book_total IS NOT NULL OR cash_book_before IS NOT NULL OR cash_book_opening IS NOT NULL OR cash_book_account_id IS NOT NULL OR late_cash IS NOT NULL)), 0::bigint);
      PERFORM t.is('11. and no late figure', day_book_late_cash(t.x(), t.d(62)), NULL::numeric);
    END IF;
  END LOOP;
  RAISE NOTICE 'ok 11  a restore brings the totals and the late money back as they were; a backup from before the columns leaves them empty';
END $$;
ROLLBACK;
