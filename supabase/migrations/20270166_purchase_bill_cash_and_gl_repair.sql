-- 20270166: one old credit bill, paid in part at the counter, put right in
-- the cash book and in the GL.
--
-- APPLIED to production on 7 Dec 2026 on the owner's word. Kept as the record; do not re-run.
--
-- What is wrong (one bill, one shop; found 7 Dec 2026)
--   The bill was saved by an old client that wrote ONE cash-book row for the
--   whole bill: PURCHASE, OUT, ref_id NULL, the bill TOTAL. The lines say
--   less than the total was paid at the counter (paid_amount; no supplier
--   payment names any line), and the supplier's balance owes the rest. So:
--     * cash book: money out is over-counted by total - paid-at-counter;
--     * GL: each line's journal was posted under the old rule that a CREDIT
--       line paid nothing (Dr 1200 total / Cr 2000 total, nothing on 1000),
--       so Payables are over-stated and Cash under-stated by paid-at-counter.
--   Today's rules write neither: post_purchase_to_ledger posts one row per
--   line for purchase_paid_at_counter(line), and gl_post_purchase_row credits
--   1000 with that figure and 2000 with the rest. Production-wide these nine
--   lines are the only live purchases whose GL cash differs from that rule.
--
-- What this does
--   (A) Cash book: the old whole-bill row is REPLACED by the rows today's
--       trigger writes, one per line, ref = the line id, amount =
--       purchase_paid_at_counter(line), same account the trigger picks (the
--       pre-check proves it is the account the old row used), mode CASH,
--       the trigger's note. Replaced, not amended: an amended bill row still
--       has ref_id NULL, which the trigger's legacy-bill guard cannot see, so
--       the next edit of any line would post that line's row on top of it
--       and count the money twice again. With line rows the bill is exactly
--       what the trigger would have written, and later edits restate it as
--       for any other bill. The DELETE writes a tombstone
--       (trg_sync_record_delete) so phones drop the old row; the new rows
--       reach them as ordinary new rows.
--   (B) GL: each line's journal is re-posted by calling the live
--       gl_post_purchase_row for exactly these rows (it drops the line's own
--       PURCHASE journal and posts it again). Deterministic: the same
--       function, the same rows, no GST on these lines, so nothing goes to
--       1250 (asserted). No other journal is touched.
--
-- Not touched: supplier balances, client balances, purchases, every other
--   cash-book row and every other GL line of the shop (post-check, by hash).
--
-- Rows are pinned by a hash of their sorted ids. No ids, names or figures
-- here: every amount is read from the rows and proved against them.
--
-- Snapshots (all pinned, registered in snap.registry):
--   snap.purchase_bill_cash_row_20270166      the old whole-bill row
--   snap.purchase_bill_new_cash_20270166      the line rows written here
--   snap.purchase_bill_gl_journals_20270166   the nine journals before
--   snap.purchase_bill_gl_lines_20270166      their lines before
--
-- UNDO, in one statement:
--   DO $u$ DECLARE r record; BEGIN
--     DELETE FROM public.account_transactions a USING snap.purchase_bill_new_cash_20270166 n WHERE a.id = n.id;
--     INSERT INTO public.account_transactions
--       (id, tenant_id, account_id, date, direction, amount, mode, ref_type, ref_id, counter_account_id, note, created_at, location_id, updated_at)
--     SELECT id, tenant_id, account_id, date, direction, amount, mode, ref_type, ref_id, counter_account_id, note, created_at, location_id, now()
--       FROM snap.purchase_bill_cash_row_20270166;
--     -- phones: the forward DELETE left a tombstone for the old row's id; a
--     -- live row under a tombstoned id would be dropped again on sync.
--     DELETE FROM public._sync_tombstones t USING snap.purchase_bill_cash_row_20270166 s
--      WHERE t.tenant_id = s.tenant_id AND t.tbl = 'account_transactions' AND t.row_id = s.id
--        AND t.deleted_at >= s.taken_at;
--     FOR r IN SELECT DISTINCT tenant_id, reference_id FROM snap.purchase_bill_gl_journals_20270166 LOOP
--       PERFORM public.gl_drop_source_journal(r.tenant_id, 'PURCHASE', r.reference_id);
--     END LOOP;
--     INSERT INTO public.gl_journals (id, tenant_id, date, reference_type, reference_id, description, created_at, updated_at, deleted_at)
--     SELECT id, tenant_id, date, reference_type, reference_id, description, created_at, updated_at, deleted_at
--       FROM snap.purchase_bill_gl_journals_20270166;
--     INSERT INTO public.gl_lines (id, tenant_id, journal_id, account_id, debit, credit, created_at, updated_at, deleted_at)
--     SELECT id, tenant_id, journal_id, account_id, debit, credit, created_at, updated_at, deleted_at
--       FROM snap.purchase_bill_gl_lines_20270166;
--   END $u$;

-- Lines whose GL cash is not what today's rule posts.
CREATE TEMP TABLE _c ON COMMIT DROP AS
SELECT p.tenant_id, p.bill_id
  FROM public.purchases p
 WHERE p.deleted_at IS NULL AND p.bill_id IS NOT NULL
   AND abs(public.purchase_paid_at_counter(p.tenant_id, p.id, p.total_amount, p.paid_amount, p.payment_type)
           - COALESCE((SELECT sum(l.credit)
                         FROM public.gl_journals j
                         JOIN public.gl_lines l ON l.journal_id = j.id AND l.deleted_at IS NULL
                        WHERE j.tenant_id = p.tenant_id AND j.reference_type = 'PURCHASE'
                          AND j.reference_id = p.id::text
                          AND l.account_id = public.gl_account_id(p.tenant_id, '1000')), 0)) > 0.005;

-- Their bills: total, date and supplier as the old client wrote them.
CREATE TEMP TABLE _bill ON COMMIT DROP AS
SELECT p.tenant_id, p.bill_id, min(p.date::date) AS d, sum(p.total_amount) AS total,
       'Purchase · ' || min(s.name) AS note
  FROM public.purchases p JOIN public.suppliers s ON s.id = p.supplier_id
 WHERE p.deleted_at IS NULL AND (p.tenant_id, p.bill_id) IN (SELECT tenant_id, bill_id FROM _c)
 GROUP BY p.tenant_id, p.bill_id;

-- The old whole-bill row: PURCHASE, OUT, no ref, on the bill's date, for the
-- bill's total, with the supplier's name as the old client wrote it.
CREATE TEMP TABLE _old ON COMMIT DROP AS
SELECT a.*, b.bill_id
  FROM public.account_transactions a
  JOIN _bill b ON b.tenant_id = a.tenant_id AND b.d = a.date::date AND b.total = a.amount AND b.note = a.note
 WHERE a.ref_type = 'PURCHASE' AND a.ref_id IS NULL AND a.direction = 'OUT';

-- The lines: every live line of the bill that has such a row.
CREATE TEMP TABLE _ln ON COMMIT DROP AS
SELECT p.* FROM public.purchases p
 WHERE p.deleted_at IS NULL AND (p.tenant_id, p.bill_id) IN (SELECT tenant_id, bill_id FROM _old);

CREATE TEMP TABLE _jr ON COMMIT DROP AS
SELECT j.* FROM public.gl_journals j JOIN _ln l ON j.tenant_id = l.tenant_id
 WHERE j.reference_type = 'PURCHASE' AND j.reference_id = l.id::text;

CREATE TEMP TABLE _before ON COMMIT DROP AS
SELECT (SELECT md5(string_agg(a.id || ':' || a.amount::text || ':' || a.account_id || ':' || a.direction, ',' ORDER BY a.id))
          FROM public.account_transactions a
         WHERE a.tenant_id IN (SELECT tenant_id FROM _ln)
           AND a.id NOT IN (SELECT id FROM _old)) AS cash_hash,
       (SELECT md5(string_agg(l.id::text || ':' || l.debit::text || ':' || l.credit::text, ',' ORDER BY l.id))
          FROM public.gl_lines l
         WHERE l.tenant_id IN (SELECT tenant_id FROM _ln) AND l.deleted_at IS NULL
           AND l.journal_id NOT IN (SELECT id FROM _jr)) AS gl_hash,
       (SELECT md5(string_agg(c.id || ':' || COALESCE(c.outstanding_balance, 0)::text, ',' ORDER BY c.id))
          FROM public.clients c
         WHERE c.tenant_id IN (SELECT tenant_id FROM _ln)) AS client_hash,
       (SELECT md5(string_agg(s.id || ':' || COALESCE(s.balance, 0)::text, ',' ORDER BY s.id))
          FROM public.suppliers s
         WHERE s.tenant_id IN (SELECT tenant_id FROM _ln)) AS supplier_hash,
       (SELECT md5(string_agg(p.id || ':' || COALESCE(p.total_amount, 0)::text || ':' || COALESCE(p.paid_amount, 0)::text
                              || ':' || COALESCE(p.payment_type, '') || ':' || COALESCE(p.deleted_at::text, ''), ',' ORDER BY p.id))
          FROM public.purchases p
         WHERE p.tenant_id IN (SELECT tenant_id FROM _ln)) AS purchase_hash,
       (SELECT sum(CASE WHEN a.direction = 'IN' THEN a.amount ELSE -a.amount END)
          FROM public.account_transactions a
         WHERE a.account_id IN (SELECT account_id FROM _old)
           AND a.tenant_id IN (SELECT tenant_id FROM _ln)) AS cash_net,
       (SELECT sum(total_amount) - sum(public.purchase_paid_at_counter(tenant_id, id, total_amount, paid_amount, payment_type))
          FROM _ln) AS over_count;

DO $pre$
DECLARE
  v_n    int;
  v_hash text;
  v_acc  record;
  r      record;
BEGIN
  IF public.is_restoring() THEN
    RAISE EXCEPTION 'A shop restore is running in this transaction; not repairing now';
  END IF;

  -- The rules this repair writes by, as they were when it was written.
  FOR r IN SELECT * FROM (VALUES
      ('public.purchase_paid_at_counter(uuid,text,numeric,numeric,text)', '499dceb3410fc03a48456b727d23e348'),
      ('public.gl_post_purchase_row(purchases)',                          '0635cc86505079a29927def35ebcb536'),
      ('public.post_purchase_to_ledger()',                                '33f831c37b7ba85037a3048129a49a9e'),
      ('public.purchase_line_input_gst(purchases)',                       '64797cef7c24bb44e34d2dfe18bd1cbf')) v(sig, m) LOOP
    IF to_regprocedure(r.sig) IS NULL
       OR (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure(r.sig)) IS DISTINCT FROM r.m THEN
      RAISE EXCEPTION '% is missing or not the body this repair mirrors; re-read it first', r.sig;
    END IF;
  END LOOP;

  SELECT count(*), md5(string_agg(id, ',' ORDER BY id)) INTO v_n, v_hash FROM _ln;
  IF v_n <> 9 OR v_hash IS DISTINCT FROM '205ec1bed4f9de6b17835efdd893ab99' THEN
    RAISE EXCEPTION 'line set changed (found %, hash %); re-check before repairing', v_n, v_hash;
  END IF;
  SELECT count(*), md5(string_agg(id, ',' ORDER BY id)) INTO v_n, v_hash FROM _old;
  IF v_n <> 1 OR v_hash IS DISTINCT FROM '263f2eaeb47f8a1108fecec5b5f3271c' THEN
    RAISE EXCEPTION 'whole-bill cash row changed (found %, hash %); re-check before repairing', v_n, v_hash;
  END IF;

  IF (SELECT count(*) FROM _c WHERE (tenant_id, bill_id) IN (SELECT tenant_id, bill_id FROM _old)) <> 9 THEN
    RAISE EXCEPTION 'not every line of the bill carries the old GL shape';
  END IF;
  -- One bill, one shop, one supplier, one date; credit lines; no GST claimed.
  IF (SELECT count(DISTINCT (tenant_id, bill_id, supplier_id, date::date)) FROM _ln) <> 1
     OR EXISTS (SELECT 1 FROM _ln WHERE UPPER(COALESCE(payment_type, '')) NOT IN ('CREDIT', 'UDHAAR', 'POST-CAPITAL'))
     OR EXISTS (SELECT 1 FROM public.purchases p WHERE p.id IN (SELECT id FROM _ln) AND public.purchase_line_input_gst(p) <> 0) THEN
    RAISE EXCEPTION 'the lines are no longer one credit bill without claimed GST';
  END IF;
  -- Paid at the counter, nothing later; less than the total; something paid.
  IF EXISTS (SELECT 1 FROM public.supplier_payments sp JOIN _ln l ON sp.tenant_id = l.tenant_id AND sp.purchase_id = l.id)
     OR (SELECT over_count FROM _before) <= 0
     OR EXISTS (SELECT 1 FROM _ln l WHERE public.purchase_paid_at_counter(l.tenant_id, l.id, l.total_amount, l.paid_amount, l.payment_type) <= 0) THEN
    RAISE EXCEPTION 'paid-at-counter no longer explains the bill (a payment names a line, or nothing is over-counted)';
  END IF;
  -- No line has a cash-book row of its own yet.
  IF EXISTS (SELECT 1 FROM public.account_transactions a JOIN _ln l ON a.tenant_id = l.tenant_id
              WHERE a.ref_type = 'PURCHASE' AND a.ref_id = l.id) THEN
    RAISE EXCEPTION 'a line already has its own cash-book row';
  END IF;
  -- Each line has exactly one live journal, the old shape: Dr 1200 = Cr 2000 = total.
  IF (SELECT count(*) FROM _jr) <> 9 OR EXISTS (SELECT 1 FROM _jr WHERE deleted_at IS NOT NULL)
     OR EXISTS (SELECT 1 FROM _ln l
                 WHERE (SELECT COALESCE(sum(gl.debit), 0) FROM public.gl_lines gl JOIN _jr j ON j.id = gl.journal_id
                         WHERE j.reference_id = l.id AND gl.deleted_at IS NULL
                           AND gl.account_id = public.gl_account_id(l.tenant_id, '1200')) <> l.total_amount
                    OR (SELECT COALESCE(sum(gl.credit), 0) FROM public.gl_lines gl JOIN _jr j ON j.id = gl.journal_id
                         WHERE j.reference_id = l.id AND gl.deleted_at IS NULL
                           AND gl.account_id = public.gl_account_id(l.tenant_id, '2000')) <> l.total_amount
                    OR (SELECT count(*) FROM public.gl_lines gl JOIN _jr j ON j.id = gl.journal_id
                         WHERE j.reference_id = l.id AND gl.deleted_at IS NULL) <> 2) THEN
    RAISE EXCEPTION 'a line''s journal is not the old Dr 1200 / Cr 2000 shape';
  END IF;
  -- The account today's trigger would pick is the one the old row used.
  SELECT * INTO v_acc FROM public.accounts
   WHERE tenant_id = (SELECT tenant_id FROM _old) AND deleted_at IS NULL AND type = 'CASH'
   ORDER BY is_default DESC, created_at ASC LIMIT 1;
  IF v_acc IS NULL OR COALESCE(v_acc.linked_bank_account_id, v_acc.id) IS DISTINCT FROM (SELECT account_id FROM _old) THEN
    RAISE EXCEPTION 'the trigger would post to a different account than the old row; not moving money between accounts';
  END IF;
END
$pre$;

CREATE TABLE snap.purchase_bill_cash_row_20270166 AS
SELECT a.*, now() AS taken_at FROM public.account_transactions a WHERE a.id IN (SELECT id FROM _old);
CREATE TABLE snap.purchase_bill_gl_journals_20270166 AS
SELECT j.*, now() AS taken_at FROM public.gl_journals j WHERE j.id IN (SELECT id FROM _jr);
CREATE TABLE snap.purchase_bill_gl_lines_20270166 AS
SELECT gl.*, now() AS taken_at FROM public.gl_lines gl WHERE gl.journal_id IN (SELECT id FROM _jr);

-- (A) the cash book
DELETE FROM public.account_transactions a USING _old o WHERE a.id = o.id AND a.tenant_id = o.tenant_id;

CREATE TABLE snap.purchase_bill_new_cash_20270166 (LIKE public.account_transactions);
ALTER TABLE snap.purchase_bill_new_cash_20270166 ADD COLUMN taken_at timestamptz;
WITH ins AS (
  INSERT INTO public.account_transactions
    (id, tenant_id, account_id, date, direction, amount, mode, ref_type, ref_id, note)
  SELECT 'ATX-' || substr(md5(l.id || clock_timestamp()::text), 1, 12),
         l.tenant_id, o.account_id, COALESCE(l.date::date, CURRENT_DATE), 'OUT',
         public.purchase_paid_at_counter(l.tenant_id, l.id, l.total_amount, l.paid_amount, l.payment_type),
         'CASH', 'PURCHASE', l.id,
         'Purchase · ' || COALESCE((SELECT s.name FROM public.suppliers s WHERE s.id = l.supplier_id), 'supplier')
    FROM _ln l JOIN _old o ON o.tenant_id = l.tenant_id AND o.bill_id = l.bill_id
  RETURNING *)
INSERT INTO snap.purchase_bill_new_cash_20270166 SELECT ins.*, now() FROM ins;

-- (B) the GL, through the live posting function, these rows only
DO $gl$
DECLARE p public.purchases;
BEGIN
  FOR p IN SELECT * FROM public.purchases WHERE id IN (SELECT id FROM _ln) ORDER BY id LOOP
    PERFORM public.gl_post_purchase_row(p);
  END LOOP;
END
$gl$;

INSERT INTO snap.registry (table_name, reason, row_count, expires_at) VALUES
  ('purchase_bill_cash_row_20270166',    '20270166: the old whole-bill cash-book row removed (undo source)', 1, NULL),
  ('purchase_bill_new_cash_20270166',    '20270166: the per-line cash-book rows written in its place (undo: delete these)', 9, NULL),
  ('purchase_bill_gl_journals_20270166', '20270166: the bill''s PURCHASE journals before re-posting (undo source)', 9, NULL),
  ('purchase_bill_gl_lines_20270166',    '20270166: their GL lines before re-posting (undo source)',
   (SELECT count(*) FROM snap.purchase_bill_gl_lines_20270166), NULL);

DO $post$
DECLARE
  b       record;
  v_new   numeric;
  v_paid  numeric;
  v_total numeric;
  v_net   numeric;
BEGIN
  SELECT * INTO b FROM _before;
  SELECT sum(public.purchase_paid_at_counter(tenant_id, id, total_amount, paid_amount, payment_type)), sum(total_amount)
    INTO v_paid, v_total FROM _ln;

  -- (A) nine OUT rows, one per line, on the old row's account, summing to what was paid
  SELECT sum(amount) INTO v_new FROM public.account_transactions a
   WHERE a.id IN (SELECT id FROM snap.purchase_bill_new_cash_20270166);
  IF (SELECT count(*) FROM snap.purchase_bill_new_cash_20270166) <> 9
     OR (SELECT count(*) FROM public.account_transactions WHERE id IN (SELECT id FROM _old)) <> 0
     OR v_new IS DISTINCT FROM v_paid
     OR EXISTS (SELECT 1 FROM snap.purchase_bill_new_cash_20270166 n
                 WHERE n.direction <> 'OUT' OR n.account_id <> (SELECT account_id FROM _old)
                    OR n.ref_type <> 'PURCHASE' OR n.ref_id NOT IN (SELECT id FROM _ln))
     OR (SELECT count(DISTINCT ref_id) FROM snap.purchase_bill_new_cash_20270166) <> 9 THEN
    RAISE EXCEPTION 'cash book: the line rows are not what the trigger writes';
  END IF;
  -- the account moves by exactly the over-count
  SELECT sum(CASE WHEN a.direction = 'IN' THEN a.amount ELSE -a.amount END) INTO v_net
    FROM public.account_transactions a
   WHERE a.account_id IN (SELECT account_id FROM _old) AND a.tenant_id IN (SELECT tenant_id FROM _ln);
  IF v_net - b.cash_net IS DISTINCT FROM b.over_count THEN
    RAISE EXCEPTION 'cash account moved by %, not by the over-count %', v_net - b.cash_net, b.over_count;
  END IF;

  -- (B) per line: Dr 1200 total, Cr 1000 paid at the counter, Cr 2000 the rest; nothing else
  IF EXISTS (
       SELECT 1 FROM _ln l
        WHERE (SELECT count(*) FROM public.gl_journals j
                WHERE j.tenant_id = l.tenant_id AND j.reference_type = 'PURCHASE' AND j.reference_id = l.id::text) <> 1
           OR (SELECT COALESCE(sum(gl.debit), 0) FROM public.gl_lines gl JOIN public.gl_journals j ON j.id = gl.journal_id
                WHERE j.tenant_id = l.tenant_id AND j.reference_type = 'PURCHASE' AND j.reference_id = l.id::text
                  AND gl.account_id = public.gl_account_id(l.tenant_id, '1200')) <> l.total_amount
           OR (SELECT COALESCE(sum(gl.credit), 0) FROM public.gl_lines gl JOIN public.gl_journals j ON j.id = gl.journal_id
                WHERE j.tenant_id = l.tenant_id AND j.reference_type = 'PURCHASE' AND j.reference_id = l.id::text
                  AND gl.account_id = public.gl_account_id(l.tenant_id, '1000'))
              <> public.purchase_paid_at_counter(l.tenant_id, l.id, l.total_amount, l.paid_amount, l.payment_type)
           OR (SELECT COALESCE(sum(gl.credit), 0) FROM public.gl_lines gl JOIN public.gl_journals j ON j.id = gl.journal_id
                WHERE j.tenant_id = l.tenant_id AND j.reference_type = 'PURCHASE' AND j.reference_id = l.id::text
                  AND gl.account_id = public.gl_account_id(l.tenant_id, '2000'))
              <> l.total_amount - public.purchase_paid_at_counter(l.tenant_id, l.id, l.total_amount, l.paid_amount, l.payment_type)
           OR EXISTS (SELECT 1 FROM public.gl_lines gl JOIN public.gl_journals j ON j.id = gl.journal_id
                       WHERE j.tenant_id = l.tenant_id AND j.reference_type = 'PURCHASE' AND j.reference_id = l.id::text
                         AND gl.account_id NOT IN (public.gl_account_id(l.tenant_id, '1000'),
                                                   public.gl_account_id(l.tenant_id, '1200'),
                                                   public.gl_account_id(l.tenant_id, '2000')))) THEN
    RAISE EXCEPTION 'GL: a line''s journal is not what gl_post_purchase_row writes';
  END IF;
  -- the shop's GL still balances
  IF (SELECT sum(gl.debit) - sum(gl.credit) FROM public.gl_lines gl
       WHERE gl.tenant_id IN (SELECT tenant_id FROM _ln) AND gl.deleted_at IS NULL) <> 0 THEN
    RAISE EXCEPTION 'GL: the shop no longer balances';
  END IF;

  -- nothing else moved
  IF b.cash_hash IS DISTINCT FROM (SELECT md5(string_agg(a.id || ':' || a.amount::text || ':' || a.account_id || ':' || a.direction, ',' ORDER BY a.id))
                                     FROM public.account_transactions a
                                    WHERE a.tenant_id IN (SELECT tenant_id FROM _ln)
                                      AND a.id NOT IN (SELECT id FROM snap.purchase_bill_new_cash_20270166))
     OR b.gl_hash IS DISTINCT FROM (SELECT md5(string_agg(l.id::text || ':' || l.debit::text || ':' || l.credit::text, ',' ORDER BY l.id))
                                      FROM public.gl_lines l
                                      JOIN public.gl_journals j ON j.id = l.journal_id
                                     WHERE l.tenant_id IN (SELECT tenant_id FROM _ln) AND l.deleted_at IS NULL
                                       AND NOT (j.reference_type = 'PURCHASE' AND j.reference_id IN (SELECT id::text FROM _ln)))
     OR b.client_hash IS DISTINCT FROM (SELECT md5(string_agg(c.id || ':' || COALESCE(c.outstanding_balance, 0)::text, ',' ORDER BY c.id))
                                          FROM public.clients c
                                         WHERE c.tenant_id IN (SELECT tenant_id FROM _ln))
     OR b.supplier_hash IS DISTINCT FROM (SELECT md5(string_agg(s.id || ':' || COALESCE(s.balance, 0)::text, ',' ORDER BY s.id))
                                            FROM public.suppliers s
                                           WHERE s.tenant_id IN (SELECT tenant_id FROM _ln))
     OR b.purchase_hash IS DISTINCT FROM (SELECT md5(string_agg(p.id || ':' || COALESCE(p.total_amount, 0)::text || ':' || COALESCE(p.paid_amount, 0)::text
                                                                || ':' || COALESCE(p.payment_type, '') || ':' || COALESCE(p.deleted_at::text, ''), ',' ORDER BY p.id))
                                            FROM public.purchases p
                                           WHERE p.tenant_id IN (SELECT tenant_id FROM _ln)) THEN
    RAISE EXCEPTION 'post-check failed: another cash-book row, GL line, client, supplier or purchase changed';
  END IF;
END
$post$;
