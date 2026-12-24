-- 20270160: five old PURCHASE_EDIT cash-book rows that count money twice go.
--
-- APPLIED to production on 7 Dec 2026 on the owner's word. Kept as the record; do not re-run.
--
-- What is wrong (fault 21, closed for new edits by 20270112)
--   Before 20270112, an edit of a purchase from the web did two things: the
--   row update fired post_purchase_to_ledger, which restates the line's own
--   PURCHASE entry, AND reconcile_purchase_money inserted the difference a
--   second time as a PURCHASE_EDIT entry. Five such entries exist, all in one
--   shop, all IN, all in the shop's default cash account:
--     * three "switched to credit, reversing cash paid" (one bill, three
--       lines): the trigger had already taken the line's cash OUT away, so
--       the IN gives the money back a second time. The cash was in fact paid
--       on the bill date: each line now carries a live supplier payment for
--       its full total, recorded later with its own cash-book OUT.
--     * two "amount A -> B" (one bill, two cash lines): the trigger restated
--       each line's PURCHASE entry at the new figure, so the IN of A - B gives
--       back money already given back.
--
-- Bar for inclusion (records that name the row)
--   Each entry names its purchase line in ref_id and the edit in its note.
--   Asserted per row:
--     credit switch: the line is CREDIT and live; it has NO PURCHASE entry;
--       its live supplier payments sum to its total and each has its own
--       cash-book OUT; the entry's amount = the line total.
--     amount change: the line is CASH and live; its PURCHASE entry is one OUT
--       equal to purchase_paid_at_counter(line); the entry's amount = A - B
--       read from its note, and B = the line's total.
--
-- What this does: deletes those five account_transactions rows. Nothing else.
--
-- Triggers that fire on the DELETE
--   trg_gl_sale_receipts (acts only on ref_type SALE: nothing) and
--   trg_sync_record_delete (tombstone so phones drop the rows). No GL journal
--   was ever written for a PURCHASE_EDIT entry, so the GL does not change.
--   Supplier balances, purchases and client balances are not touched. The
--   post-check proves GL lines, client balances, supplier balances, every
--   purchase row and every other cash-book row are byte-for-byte unchanged.
--
-- Rows are pinned by a hash of their sorted ids. No ids or figures here.
--
-- Snapshot: snap.purchase_edit_rows_20270160 holds the five full rows.
-- UNDO, in one statement:
--   INSERT INTO public.account_transactions
--     (id, tenant_id, account_id, date, direction, amount, mode, ref_type,
--      ref_id, counter_account_id, note, created_at, location_id, updated_at)
--   SELECT id, tenant_id, account_id, date, direction, amount, mode, ref_type,
--          ref_id, counter_account_id, note, created_at, location_id, now()
--     FROM snap.purchase_edit_rows_20270160;

CREATE TEMP TABLE _pe ON COMMIT DROP AS
SELECT a.id, a.tenant_id, a.ref_id, a.amount, a.note
  FROM public.account_transactions a
 WHERE a.ref_type = 'PURCHASE_EDIT';

CREATE TEMP TABLE _before ON COMMIT DROP AS
SELECT (SELECT md5(string_agg(a.id || ':' || a.amount::text || ':' || a.account_id || ':' || a.direction, ',' ORDER BY a.id))
          FROM public.account_transactions a
         WHERE a.tenant_id IN (SELECT tenant_id FROM _pe)
           AND a.id NOT IN (SELECT id FROM _pe)) AS cash_hash,
       (SELECT md5(string_agg(l.id::text || ':' || l.debit::text || ':' || l.credit::text, ',' ORDER BY l.id))
          FROM public.gl_lines l
         WHERE l.tenant_id IN (SELECT tenant_id FROM _pe) AND l.deleted_at IS NULL) AS gl_hash,
       (SELECT md5(string_agg(c.id || ':' || COALESCE(c.outstanding_balance, 0)::text, ',' ORDER BY c.id))
          FROM public.clients c
         WHERE c.tenant_id IN (SELECT tenant_id FROM _pe)) AS client_hash,
       (SELECT md5(string_agg(s.id || ':' || COALESCE(s.balance, 0)::text, ',' ORDER BY s.id))
          FROM public.suppliers s
         WHERE s.tenant_id IN (SELECT tenant_id FROM _pe)) AS supplier_hash,
       (SELECT md5(string_agg(p.id || ':' || COALESCE(p.total_amount, 0)::text || ':' || COALESCE(p.paid_amount, 0)::text
                              || ':' || COALESCE(p.payment_type, '') || ':' || COALESCE(p.deleted_at::text, ''), ',' ORDER BY p.id))
          FROM public.purchases p
         WHERE p.tenant_id IN (SELECT tenant_id FROM _pe)) AS purchase_hash;

DO $pre$
DECLARE
  v_n    int;
  v_hash text;
  v_bad  int;
BEGIN
  IF public.is_restoring() THEN
    RAISE EXCEPTION 'A shop restore is running in this transaction; not removing entries now';
  END IF;

  SELECT count(*), md5(string_agg(id, ',' ORDER BY id)) INTO v_n, v_hash FROM _pe;
  IF v_n <> 5 OR v_hash IS DISTINCT FROM 'fd4f40ed632c02fb659f4eee2aa17e39' THEN
    RAISE EXCEPTION 'PURCHASE_EDIT set changed (found %, hash %); re-check before removing', v_n, v_hash;
  END IF;

  SELECT count(*) INTO v_bad
    FROM _pe e
    JOIN public.account_transactions a ON a.id = e.id
    LEFT JOIN public.purchases p ON p.id = e.ref_id AND p.tenant_id = e.tenant_id
   WHERE a.direction <> 'IN'
      OR p.id IS NULL OR p.deleted_at IS NOT NULL
      OR NOT (
        -- credit switch
        (e.note LIKE '%switched to credit%'
         AND UPPER(COALESCE(p.payment_type, '')) IN ('CREDIT', 'UDHAAR', 'POST-CAPITAL')
         AND e.amount = p.total_amount
         AND NOT EXISTS (SELECT 1 FROM public.account_transactions x
                          WHERE x.tenant_id = e.tenant_id AND x.ref_type = 'PURCHASE' AND x.ref_id = e.ref_id)
         AND (SELECT COALESCE(sum(sp.amount), 0) FROM public.supplier_payments sp
               WHERE sp.tenant_id = e.tenant_id AND sp.purchase_id = e.ref_id AND sp.deleted_at IS NULL) = p.total_amount
         AND NOT EXISTS (SELECT 1 FROM public.supplier_payments sp
                          WHERE sp.tenant_id = e.tenant_id AND sp.purchase_id = e.ref_id AND sp.deleted_at IS NULL
                            AND NOT EXISTS (SELECT 1 FROM public.account_transactions x
                                             WHERE x.tenant_id = sp.tenant_id AND x.ref_type = 'SUPPLIER_PAYMENT'
                                               AND x.ref_id = sp.id::text AND x.direction = 'OUT'
                                               AND x.amount = sp.amount)))
        OR
        -- amount change "A -> B"
        (e.note ~ 'amount [0-9.]+ -> [0-9.]+'
         AND UPPER(COALESCE(p.payment_type, 'CASH')) NOT IN ('CREDIT', 'UDHAAR', 'POST-CAPITAL')
         AND (substring(e.note from 'amount ([0-9.]+) ->'))::numeric
             - (substring(e.note from '-> ([0-9.]+)'))::numeric = e.amount
         AND (substring(e.note from '-> ([0-9.]+)'))::numeric = p.total_amount
         AND (SELECT count(*) FROM public.account_transactions x
               WHERE x.tenant_id = e.tenant_id AND x.ref_type = 'PURCHASE' AND x.ref_id = e.ref_id) = 1
         AND (SELECT x.amount FROM public.account_transactions x
               WHERE x.tenant_id = e.tenant_id AND x.ref_type = 'PURCHASE' AND x.ref_id = e.ref_id AND x.direction = 'OUT')
             = public.purchase_paid_at_counter(p.tenant_id, p.id, p.total_amount, p.paid_amount, p.payment_type))
      );
  IF v_bad <> 0 THEN
    RAISE EXCEPTION '% of the 5 entries no longer prove a double count; not removing', v_bad;
  END IF;

  IF EXISTS (SELECT 1 FROM public.gl_journals j JOIN _pe e ON j.reference_id = e.id::text AND j.tenant_id = e.tenant_id) THEN
    RAISE EXCEPTION 'A GL journal names one of the entries; not removing';
  END IF;
END
$pre$;

CREATE TABLE snap.purchase_edit_rows_20270160 AS
SELECT a.*, now() AS taken_at
  FROM public.account_transactions a
  JOIN _pe e ON e.id = a.id AND e.tenant_id = a.tenant_id;

INSERT INTO snap.registry (table_name, reason, row_count, expires_at)
VALUES ('purchase_edit_rows_20270160',
        'rows deleted by 20270160: 5 PURCHASE_EDIT entries that counted money twice (undo source)',
        5, NULL);

DELETE FROM public.account_transactions a
 USING _pe e
 WHERE a.id = e.id AND a.tenant_id = e.tenant_id;

DO $post$
DECLARE
  b      record;
  v_left int;
  v_snap int;
BEGIN
  SELECT * INTO b FROM _before;
  SELECT count(*) INTO v_left FROM public.account_transactions WHERE ref_type = 'PURCHASE_EDIT';
  SELECT count(*) INTO v_snap FROM snap.purchase_edit_rows_20270160;

  IF v_left <> 0 OR v_snap <> 5
     OR b.cash_hash IS DISTINCT FROM (SELECT md5(string_agg(a.id || ':' || a.amount::text || ':' || a.account_id || ':' || a.direction, ',' ORDER BY a.id))
                                        FROM public.account_transactions a
                                       WHERE a.tenant_id IN (SELECT tenant_id FROM _pe))
     OR b.gl_hash IS DISTINCT FROM (SELECT md5(string_agg(l.id::text || ':' || l.debit::text || ':' || l.credit::text, ',' ORDER BY l.id))
                                      FROM public.gl_lines l
                                     WHERE l.tenant_id IN (SELECT tenant_id FROM _pe) AND l.deleted_at IS NULL)
     OR b.client_hash IS DISTINCT FROM (SELECT md5(string_agg(c.id || ':' || COALESCE(c.outstanding_balance, 0)::text, ',' ORDER BY c.id))
                                          FROM public.clients c
                                         WHERE c.tenant_id IN (SELECT tenant_id FROM _pe))
     OR b.supplier_hash IS DISTINCT FROM (SELECT md5(string_agg(s.id || ':' || COALESCE(s.balance, 0)::text, ',' ORDER BY s.id))
                                            FROM public.suppliers s
                                           WHERE s.tenant_id IN (SELECT tenant_id FROM _pe))
     OR b.purchase_hash IS DISTINCT FROM (SELECT md5(string_agg(p.id || ':' || COALESCE(p.total_amount, 0)::text || ':' || COALESCE(p.paid_amount, 0)::text
                                                                || ':' || COALESCE(p.payment_type, '') || ':' || COALESCE(p.deleted_at::text, ''), ',' ORDER BY p.id))
                                            FROM public.purchases p
                                           WHERE p.tenant_id IN (SELECT tenant_id FROM _pe)) THEN
    RAISE EXCEPTION 'post-check failed: left %, snapped %, or another cash-book row / GL / balances / purchases changed',
      v_left, v_snap;
  END IF;
END
$post$;
