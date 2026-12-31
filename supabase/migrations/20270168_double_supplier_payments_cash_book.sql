-- 20270168: supplier payments counted twice in one shop's cash book.
--
-- APPLIED to production on 7 Dec 2026 on the owner's word. Kept as the record; do not re-run.
--
-- What is wrong (one shop; found 7 Dec 2026)
--   An old client wrote each cash supplier payment into the cash book as ONE
--   row per payment action: ref_type PURCHASE, ref_id NULL, OUT, the sum of
--   the payment rows it saved at that moment, note 'Supplier payment · ...'.
--   The backfill 20260815181610 (backfill_cash_supplier_payments_to_ledger)
--   later wrote one SUPPLIER_PAYMENT row per supplier payment for every cash
--   payment that had no OUT row naming it. Its guard looked for ref_id = the
--   payment id, or ref_id = the payment's bill with the same amount and date;
--   the old rows carry ref_id NULL and a summed amount, so it could not see
--   them, and those payments now leave the cash book twice. The GL is right:
--   each payment has one SUPPLIER_PAYMENT journal and the old rows have none.
--
-- Which side goes
--   The OLD rows go; the backfilled rows stay. The backfilled rows are what
--   post_supplier_payment_to_ledger writes today: ref = the payment id, the
--   payment's amount, date and account. Every path that later changes a
--   payment works only on rows that name it:
--     * edit (amount, date, method): deletes the SUPPLIER_PAYMENT rows with
--       ref_id = the payment and writes one afresh;
--     * delete (deleted_at set): deletes the rows with ref_id = the payment;
--     * insert: skips if a row naming the payment already exists.
--   Remove the backfilled rows instead and the next edit of any of those
--   payments would write a row naming it while the old summed row stayed,
--   doubling it again; a delete would leave the old row behind for money
--   that never left. The old rows are invisible to every path: nothing
--   names them, delete_purchase and post_purchase_to_ledger only see rows
--   whose ref_id is a bill line. Reports that split purchase cash from
--   supplier payments (CashFlowReport, supplierCashOut) also read the
--   backfilled rows correctly and file the old rows as purchase cash.
--
-- Bar for inclusion, per old row (every test from records that name rows)
--   * PURCHASE, OUT, ref_id NULL, note 'Supplier payment · <name>';
--   * its payments: live CASH supplier_payments of the same shop, one
--     supplier whose name is the note's, the same date, created within ten
--     seconds of the old row;
--   * their amounts sum exactly to the old row;
--   * every one of them has exactly one SUPPLIER_PAYMENT row naming it, on
--     the old row's account, OUT, the same amount;
--   * no payment is claimed by two old rows.
--   The old rows and the backfilled rows are pinned by a hash of their
--   sorted ids. No ids, names or figures here.
--
-- Independent of 20270166: neither selects, pins or hashes the other's rows
--   (its own rows are excluded from each before/after hash at run time).
--
-- Not touched: the backfilled rows, every other cash-book row, the GL,
--   supplier payments, supplier and client balances (post-check, by hash).
--
-- Snapshot: snap.double_supplier_payment_rows_20270168 (the removed rows,
--   registered in snap.registry).
--
-- UNDO, in one statement:
--   DO $u$ BEGIN
--     INSERT INTO public.account_transactions
--       (id, tenant_id, account_id, date, direction, amount, mode, ref_type, ref_id, counter_account_id, note, created_at, location_id, updated_at)
--     SELECT id, tenant_id, account_id, date, direction, amount, mode, ref_type, ref_id, counter_account_id, note, created_at, location_id, now()
--       FROM snap.double_supplier_payment_rows_20270168;
--     -- phones: the forward DELETE left tombstones for these ids; a live row
--     -- under a tombstoned id would be dropped again on sync.
--     DELETE FROM public._sync_tombstones t USING snap.double_supplier_payment_rows_20270168 s
--      WHERE t.tenant_id = s.tenant_id AND t.tbl = 'account_transactions' AND t.row_id = s.id
--        AND t.deleted_at >= s.taken_at;
--   END $u$;

-- Old summed rows that look like supplier payments.
CREATE TEMP TABLE _cand ON COMMIT DROP AS
SELECT a.*
  FROM public.account_transactions a
 WHERE a.ref_type = 'PURCHASE' AND a.ref_id IS NULL AND a.direction = 'OUT'
   AND a.note LIKE 'Supplier payment · %';

-- Each candidate's payments.
CREATE TEMP TABLE _pay ON COMMIT DROP AS
SELECT c.id AS old_id, sp.id AS sp_id, sp.supplier_id, sp.amount
  FROM _cand c
  JOIN public.supplier_payments sp
    ON sp.tenant_id = c.tenant_id
   AND sp.deleted_at IS NULL
   AND UPPER(COALESCE(sp.payment_method, 'CASH')) = 'CASH'
   AND sp.date = c.date::date
   AND 'Supplier payment · ' || sp.supplier_name = c.note
   AND abs(extract(epoch FROM sp.created_at - c.created_at)) <= 10;

-- The cash-book rows naming those payments.
CREATE TEMP TABLE _tw ON COMMIT DROP AS
SELECT x.*, p.old_id
  FROM _pay p
  JOIN _cand c ON c.id = p.old_id
  JOIN public.account_transactions x
    ON x.tenant_id = c.tenant_id AND x.ref_type = 'SUPPLIER_PAYMENT' AND x.ref_id = p.sp_id;

-- Old rows that meet the bar.
CREATE TEMP TABLE _del ON COMMIT DROP AS
SELECT c.*
  FROM _cand c
 WHERE EXISTS (SELECT 1 FROM _pay p WHERE p.old_id = c.id)
   AND (SELECT count(DISTINCT supplier_id) FROM _pay p WHERE p.old_id = c.id) = 1
   AND (SELECT sum(amount) FROM _pay p WHERE p.old_id = c.id) = c.amount
   AND NOT EXISTS (SELECT 1 FROM _pay p WHERE p.old_id = c.id
                     AND (SELECT count(*) FROM _pay q WHERE q.sp_id = p.sp_id) <> 1)
   AND NOT EXISTS (
         SELECT 1 FROM _pay p
          WHERE p.old_id = c.id
            AND (SELECT count(*) FROM public.account_transactions x
                  WHERE x.tenant_id = c.tenant_id AND x.ref_type = 'SUPPLIER_PAYMENT' AND x.ref_id = p.sp_id) <> 1)
   AND NOT EXISTS (
         SELECT 1 FROM _pay p JOIN _tw t ON t.ref_id = p.sp_id AND t.old_id = c.id
          WHERE p.old_id = c.id
            AND (t.account_id <> c.account_id OR t.direction <> 'OUT' OR t.amount <> p.amount));

DELETE FROM _tw WHERE old_id NOT IN (SELECT id FROM _del);

CREATE TEMP TABLE _before ON COMMIT DROP AS
SELECT (SELECT md5(string_agg(a.id || ':' || a.amount::text || ':' || a.account_id || ':' || a.direction
                              || ':' || a.date::text || ':' || COALESCE(a.ref_id, ''), ',' ORDER BY a.id))
          FROM public.account_transactions a
         WHERE a.tenant_id IN (SELECT tenant_id FROM _del)
           AND a.id NOT IN (SELECT id FROM _del)) AS cash_hash,
       (SELECT md5(string_agg(a.id || ':' || a.amount::text || ':' || a.account_id || ':' || a.direction
                              || ':' || a.date::text || ':' || a.ref_id, ',' ORDER BY a.id))
          FROM public.account_transactions a WHERE a.id IN (SELECT id FROM _tw)) AS twin_hash,
       (SELECT md5(string_agg(l.id::text || ':' || l.account_id::text || ':' || l.debit::text || ':' || l.credit::text
                              || ':' || COALESCE(l.deleted_at::text, ''), ',' ORDER BY l.id))
          FROM public.gl_lines l
         WHERE l.tenant_id IN (SELECT tenant_id FROM _del)) AS gl_hash,
       (SELECT md5(string_agg(sp.id || ':' || sp.amount::text || ':' || sp.date::text || ':' || COALESCE(sp.payment_method, '')
                              || ':' || COALESCE(sp.deleted_at::text, ''), ',' ORDER BY sp.id))
          FROM public.supplier_payments sp
         WHERE sp.tenant_id IN (SELECT tenant_id FROM _del)) AS payment_hash,
       (SELECT md5(string_agg(c.id || ':' || COALESCE(c.outstanding_balance, 0)::text, ',' ORDER BY c.id))
          FROM public.clients c
         WHERE c.tenant_id IN (SELECT tenant_id FROM _del)) AS client_hash,
       (SELECT md5(string_agg(s.id || ':' || COALESCE(s.balance, 0)::text, ',' ORDER BY s.id))
          FROM public.suppliers s
         WHERE s.tenant_id IN (SELECT tenant_id FROM _del)) AS supplier_hash,
       (SELECT sum(CASE WHEN a.direction = 'IN' THEN a.amount ELSE -a.amount END)
          FROM public.account_transactions a
         WHERE a.account_id IN (SELECT account_id FROM _del)
           AND a.tenant_id IN (SELECT tenant_id FROM _del)) AS cash_net,
       (SELECT sum(amount) FROM _del) AS removed;

DO $pre$
DECLARE
  v_n    int;
  v_hash text;
  r      record;
BEGIN
  IF public.is_restoring() THEN
    RAISE EXCEPTION 'A shop restore is running in this transaction; not repairing now';
  END IF;
  -- The case for keeping the backfilled rows rests on these bodies: the
  -- payment trigger touches only rows naming the payment, and a delete
  -- leaves a tombstone for phones.
  FOR r IN SELECT * FROM (VALUES
      ('public.post_supplier_payment_to_ledger()', 'b336e885a84a9b00797a6c3b2adede02'),
      ('public.sync_record_delete()',              'c731f89704d8b1431f36008f7fed55c1')) v(sig, m) LOOP
    IF to_regprocedure(r.sig) IS NULL
       OR (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure(r.sig)) IS DISTINCT FROM r.m THEN
      RAISE EXCEPTION '% is missing or not the body this repair was reasoned against; re-read it first', r.sig;
    END IF;
  END LOOP;
  IF (SELECT count(*) FROM _cand) <> (SELECT count(*) FROM _del) THEN
    RAISE EXCEPTION 'an old supplier-payment row does not meet the bar; re-check before repairing';
  END IF;
  SELECT count(*), md5(string_agg(id, ',' ORDER BY id)) INTO v_n, v_hash FROM _del;
  IF v_n <> 5 OR v_hash IS DISTINCT FROM 'df33de9d19a5ec939e57d3dcc4deb050' THEN
    RAISE EXCEPTION 'old row set changed (found %, hash %); re-check before repairing', v_n, v_hash;
  END IF;
  SELECT count(*), md5(string_agg(id, ',' ORDER BY id)) INTO v_n, v_hash FROM _tw;
  IF v_n <> 12 OR v_hash IS DISTINCT FROM '0775cbe59f602e93f2718639369afa5f' THEN
    RAISE EXCEPTION 'backfilled row set changed (found %, hash %); re-check before repairing', v_n, v_hash;
  END IF;
  IF (SELECT sum(amount) FROM _tw) IS DISTINCT FROM (SELECT sum(amount) FROM _del)
     OR (SELECT count(DISTINCT tenant_id) FROM _del) <> 1
     OR (SELECT count(DISTINCT account_id) FROM _del) <> 1 THEN
    RAISE EXCEPTION 'the old rows and the backfilled rows no longer agree, or span more than one shop or account';
  END IF;
END
$pre$;

CREATE TABLE snap.double_supplier_payment_rows_20270168 AS
SELECT a.*, now() AS taken_at FROM public.account_transactions a WHERE a.id IN (SELECT id FROM _del);

DELETE FROM public.account_transactions a USING _del d WHERE a.id = d.id AND a.tenant_id = d.tenant_id;

INSERT INTO snap.registry (table_name, reason, row_count, expires_at) VALUES
  ('double_supplier_payment_rows_20270168',
   '20270168: old summed supplier-payment cash-book rows removed (undo source)', 5, NULL);

DO $post$
DECLARE
  b     record;
  v_net numeric;
BEGIN
  SELECT * INTO b FROM _before;
  IF (SELECT count(*) FROM public.account_transactions WHERE id IN (SELECT id FROM _del)) <> 0
     OR (SELECT count(*) FROM snap.double_supplier_payment_rows_20270168) <> 5 THEN
    RAISE EXCEPTION 'the old rows were not all removed, or the snapshot is incomplete';
  END IF;
  SELECT sum(CASE WHEN a.direction = 'IN' THEN a.amount ELSE -a.amount END) INTO v_net
    FROM public.account_transactions a
   WHERE a.account_id IN (SELECT account_id FROM _del) AND a.tenant_id IN (SELECT tenant_id FROM _del);
  IF v_net - b.cash_net IS DISTINCT FROM b.removed THEN
    RAISE EXCEPTION 'cash account moved by %, not by the double count %', v_net - b.cash_net, b.removed;
  END IF;
  IF b.cash_hash IS DISTINCT FROM (SELECT md5(string_agg(a.id || ':' || a.amount::text || ':' || a.account_id || ':' || a.direction
                                                         || ':' || a.date::text || ':' || COALESCE(a.ref_id, ''), ',' ORDER BY a.id))
                                     FROM public.account_transactions a WHERE a.tenant_id IN (SELECT tenant_id FROM _del))
     OR b.twin_hash IS DISTINCT FROM (SELECT md5(string_agg(a.id || ':' || a.amount::text || ':' || a.account_id || ':' || a.direction
                                                            || ':' || a.date::text || ':' || a.ref_id, ',' ORDER BY a.id))
                                        FROM public.account_transactions a WHERE a.id IN (SELECT id FROM _tw))
     OR b.gl_hash IS DISTINCT FROM (SELECT md5(string_agg(l.id::text || ':' || l.account_id::text || ':' || l.debit::text || ':' || l.credit::text
                                                          || ':' || COALESCE(l.deleted_at::text, ''), ',' ORDER BY l.id))
                                      FROM public.gl_lines l WHERE l.tenant_id IN (SELECT tenant_id FROM _del))
     OR b.payment_hash IS DISTINCT FROM (SELECT md5(string_agg(sp.id || ':' || sp.amount::text || ':' || sp.date::text || ':' || COALESCE(sp.payment_method, '')
                                                               || ':' || COALESCE(sp.deleted_at::text, ''), ',' ORDER BY sp.id))
                                           FROM public.supplier_payments sp WHERE sp.tenant_id IN (SELECT tenant_id FROM _del))
     OR b.client_hash IS DISTINCT FROM (SELECT md5(string_agg(c.id || ':' || COALESCE(c.outstanding_balance, 0)::text, ',' ORDER BY c.id))
                                          FROM public.clients c WHERE c.tenant_id IN (SELECT tenant_id FROM _del))
     OR b.supplier_hash IS DISTINCT FROM (SELECT md5(string_agg(s.id || ':' || COALESCE(s.balance, 0)::text, ',' ORDER BY s.id))
                                            FROM public.suppliers s WHERE s.tenant_id IN (SELECT tenant_id FROM _del)) THEN
    RAISE EXCEPTION 'post-check failed: another cash-book row, a backfilled row, a GL line, a payment, a client or a supplier changed';
  END IF;
END
$post$;
