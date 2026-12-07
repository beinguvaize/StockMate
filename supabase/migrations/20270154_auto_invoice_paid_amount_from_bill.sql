-- PREPARED, NOT APPLIED. Needs the owner's yes before it runs anywhere.
--
-- Seven automatic invoices ('INV-' || sale_id) say PAID but store a paid
-- amount of 0. (The earlier count of 8 was wrong; it is 7, all on one shop,
-- and the same 7 are the only such rows across every shop.)
--
-- What the money records say, for each of the 7 (read on 6 Dec 2026):
--   * the bill: paidAmount = totalAmount, paymentStatus PAID, method CASH or
--     BANK, not voided, no receipt money on it (receipt_paid 0);
--   * the cash book: exactly one IN row for the bill (ref SALE), amount =
--     the bill total, note 'POS sale (edited)';
--   * no client_payments row names the bill (allocated_to, for_sale_id,
--     for_bills all checked).
-- All three agree: each bill was paid in full. How it drifted: the bills
-- were credit bills when the 30 May backfill wrote their invoices with paid
-- 0; they were later edited to cash/bank, and edit_sale's invoice write is
-- INSERT ... ON CONFLICT (id) DO NOTHING, so the existing invoice never
-- learnt the money. Nothing keeps the pair in step (see
-- project_sale_invoice_pair).
--
-- What this changes, on exactly those 7 rows: paid_amount := grand_total.
-- payment_status is already PAID and stays. grand_total equals the bill total
-- on all 7 (asserted). Nothing else moves.
--
-- Visible effect: the web Client Account statement table reads the invoice's
-- paid amount, so these 7 bills stop showing as unpaid lines there. The
-- "owes you" figure comes from sales and does not change.
--
-- Triggers on invoices UPDATE: only trg_set_updated_at (BEFORE UPDATE,
-- updated_at = now(); phones re-pull the rows). No trigger on invoices posts
-- to the cash book, GL, client balance or the sale. The post-check proves the
-- cash book, the GL and the client balances are byte-for-byte unchanged.
--
-- Independent of 20270150 (that one changes only the tax fields of an
-- overlapping set); either may run first.
--
-- Before-values: snap.auto_invoice_paid_amount_20270154 (pinned). UNDO:
--
--   UPDATE public.invoices i
--      SET paid_amount = b.paid_amount, payment_status = b.payment_status
--     FROM snap.auto_invoice_paid_amount_20270154 b
--    WHERE i.id = b.id AND i.tenant_id = b.tenant_id;

CREATE TEMP TABLE _paid0 ON COMMIT DROP AS
SELECT i.id, i.tenant_id, i.sale_id
  FROM public.invoices i
  JOIN public.sales s ON s.id = i.sale_id AND s.tenant_id = i.tenant_id AND s.deleted_at IS NULL
 WHERE i.deleted_at IS NULL
   AND i.id = 'INV-' || i.sale_id
   AND upper(COALESCE(i.payment_status, '')) = 'PAID'
   AND COALESCE(i.paid_amount, 0) = 0
   AND i.grand_total > 0;

CREATE TEMP TABLE _before ON COMMIT DROP AS
SELECT (SELECT md5(string_agg(a.id || ':' || a.amount::text || ':' || a.account_id::text, ',' ORDER BY a.id))
          FROM public.account_transactions a
         WHERE a.tenant_id IN (SELECT tenant_id FROM _paid0)) AS cash_hash,
       (SELECT md5(string_agg(l.id::text || ':' || l.debit::text || ':' || l.credit::text, ',' ORDER BY l.id))
          FROM public.gl_lines l
         WHERE l.tenant_id IN (SELECT tenant_id FROM _paid0) AND l.deleted_at IS NULL) AS gl_hash,
       (SELECT md5(string_agg(c.id || ':' || COALESCE(c.outstanding_balance, 0)::text, ',' ORDER BY c.id))
          FROM public.clients c
         WHERE c.tenant_id IN (SELECT tenant_id FROM _paid0)) AS client_hash;

DO $pre$
DECLARE
  v_n    int;
  v_hash text;
  v_bad  int;
BEGIN
  IF public.is_restoring() THEN
    RAISE EXCEPTION 'A shop restore is running in this transaction; not repairing invoices now';
  END IF;

  SELECT count(*), md5(string_agg(id, ',' ORDER BY id)) INTO v_n, v_hash FROM _paid0;
  IF v_n <> 7 OR v_hash IS DISTINCT FROM '1ee7a925d4bada76b05e3cd08cc592a4' THEN
    RAISE EXCEPTION 'Paid-but-zero invoice set changed (found %, hash %); re-check before repairing', v_n, v_hash;
  END IF;

  -- Every row: bill paid in full, not credit, not voided, no receipt money,
  -- one cash-book row equal to the total, no client payment naming it.
  SELECT count(*) INTO v_bad
    FROM _paid0 p
    JOIN public.invoices i ON i.id = p.id AND i.tenant_id = p.tenant_id
    JOIN public.sales s ON s.id = p.sale_id AND s.tenant_id = p.tenant_id
   WHERE upper(COALESCE(s."paymentStatus", '')) <> 'PAID'
      OR upper(COALESCE(s."paymentMethod", '')) = 'CREDIT'
      OR s.voided_at IS NOT NULL
      OR COALESCE(s.receipt_paid, 0) <> 0
      OR round(COALESCE(s."paidAmount", 0)::numeric, 2) <> round(s."totalAmount"::numeric, 2)
      OR i.grand_total <> round(s."totalAmount"::numeric, 2)
      OR (SELECT count(*) FROM public.account_transactions a
           WHERE a.tenant_id = p.tenant_id AND a.ref_type = 'SALE' AND a.ref_id = p.sale_id) <> 1
      OR (SELECT COALESCE(sum(a.amount), 0) FROM public.account_transactions a
           WHERE a.tenant_id = p.tenant_id AND a.ref_type = 'SALE' AND a.ref_id = p.sale_id
             AND a.direction = 'IN') <> i.grand_total
      OR EXISTS (SELECT 1 FROM public.client_payments cp
                  WHERE cp.tenant_id = p.tenant_id AND cp.deleted_at IS NULL
                    AND (cp.for_sale_id = p.sale_id
                         OR COALESCE(cp.for_bills::text, '') LIKE '%' || p.sale_id || '%'
                         OR COALESCE(cp.allocated_to::text, '') LIKE '%' || p.sale_id || '%'));
  IF v_bad <> 0 THEN
    RAISE EXCEPTION '% of the 7 rows no longer have money records that agree; not repairing', v_bad;
  END IF;
END
$pre$;

CREATE TABLE snap.auto_invoice_paid_amount_20270154 AS
SELECT i.id, i.tenant_id, i.paid_amount, i.payment_status, i.grand_total,
       i.updated_at, now() AS snapped_at
  FROM public.invoices i
  JOIN _paid0 p ON p.id = i.id AND p.tenant_id = i.tenant_id;

INSERT INTO snap.registry (table_name, reason, row_count, expires_at)
VALUES ('auto_invoice_paid_amount_20270154',
        'before 20270154: paid amount set to the total on 7 automatic invoices of fully paid bills (undo source)',
        7, NULL);

UPDATE public.invoices i
   SET paid_amount = i.grand_total
  FROM _paid0 p
 WHERE i.id = p.id AND i.tenant_id = p.tenant_id;

DO $post$
DECLARE
  v_left  int;
  v_fixed int;
  v_moved int;
  b       record;
BEGIN
  SELECT count(*) INTO v_left
    FROM public.invoices i
    JOIN public.sales s ON s.id = i.sale_id AND s.tenant_id = i.tenant_id AND s.deleted_at IS NULL
   WHERE i.deleted_at IS NULL AND i.id = 'INV-' || i.sale_id
     AND upper(COALESCE(i.payment_status, '')) = 'PAID'
     AND COALESCE(i.paid_amount, 0) = 0 AND i.grand_total > 0;

  SELECT count(*) INTO v_fixed
    FROM public.invoices i JOIN snap.auto_invoice_paid_amount_20270154 s ON s.id = i.id
   WHERE i.paid_amount = i.grand_total AND upper(i.payment_status) = 'PAID';

  SELECT count(*) INTO v_moved
    FROM public.invoices i JOIN snap.auto_invoice_paid_amount_20270154 s ON s.id = i.id
   WHERE i.grand_total IS DISTINCT FROM s.grand_total
      OR i.payment_status IS DISTINCT FROM s.payment_status;

  SELECT * INTO b FROM _before;
  IF v_left <> 0 OR v_fixed <> 7 OR v_moved <> 0
     OR b.cash_hash IS DISTINCT FROM (SELECT md5(string_agg(a.id || ':' || a.amount::text || ':' || a.account_id::text, ',' ORDER BY a.id))
                                        FROM public.account_transactions a
                                       WHERE a.tenant_id IN (SELECT tenant_id FROM _paid0))
     OR b.gl_hash IS DISTINCT FROM (SELECT md5(string_agg(l.id::text || ':' || l.debit::text || ':' || l.credit::text, ',' ORDER BY l.id))
                                      FROM public.gl_lines l
                                     WHERE l.tenant_id IN (SELECT tenant_id FROM _paid0) AND l.deleted_at IS NULL)
     OR b.client_hash IS DISTINCT FROM (SELECT md5(string_agg(c.id || ':' || COALESCE(c.outstanding_balance, 0)::text, ',' ORDER BY c.id))
                                          FROM public.clients c
                                         WHERE c.tenant_id IN (SELECT tenant_id FROM _paid0)) THEN
    RAISE EXCEPTION 'post-check failed: left %, fixed %, moved %, or cash book / GL / client balances changed',
      v_left, v_fixed, v_moved;
  END IF;
END
$post$;
