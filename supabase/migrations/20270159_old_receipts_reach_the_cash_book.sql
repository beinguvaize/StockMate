-- 20270159: ten old customer receipts reach the cash book.
--
-- APPLIED to production on 7 Dec 2026 on the owner's word. Kept as the record; do not re-run.
--
-- What is wrong
--   Ten live client_payments rows of one shop, all CASH, dated 30 May to
--   9 Jul 2026, have no cash-book entry. post_client_payment_to_ledger (today)
--   writes one account_transactions row per receipt (ref_type 'PAYMENT',
--   ref_id = the receipt id); these ten were saved before that rule reached
--   them (before 20270109 a shop with no matching account got nothing).
--   The GL already holds every one of them: each has a live PAYMENT journal
--   naming it (Dr 1000 Cash, Cr 1100 Receivables). Only the cash book is short.
--
-- Bar for inclusion (the same as 20270154: records that name the row)
--   * the receipt row itself (live, amount > 0, method CASH);
--   * its GL journal names it (reference_type PAYMENT, reference_id = id);
--   * NO cash-book row names it (ref_id = id), AND no cash-book PAYMENT row of
--     the same amount carries the customer's id instead (the old client-side
--     path wrote ref_id = client id). Nine more receipts of the same shop are
--     in that second case: their money IS in the cash book, under the
--     customer's id, so they are left out (posting them would count twice).
--
-- What this does
--   Inserts, for each of the ten, exactly the row the trigger writes today:
--   IN, the receipt amount, mode CASH, ref PAYMENT/<receipt id>, dated the
--   receipt date, into the account the trigger picks today (the shop's
--   default live CASH account; asserted to be exactly one).
--
-- Triggers that fire on the INSERT into account_transactions
--   trg_account_transactions_updated_at_filled (BEFORE INSERT, fills
--   updated_at) and trg_gl_sale_receipts (AFTER, acts only on ref_type SALE:
--   nothing for PAYMENT). No balance column is stored; balances are summed.
--   So: no GL posting (the GL already has these), no client balance change
--   (client outstanding reads client_payments, untouched). The post-check
--   proves GL lines and client balances are byte-for-byte unchanged and that
--   no other cash-book row moved.
--
-- Rows are pinned by a hash of their sorted ids. No ids or figures here.
--
-- Snapshot: snap.old_receipts_cash_book_20270159 lists the rows inserted.
-- UNDO, in one statement:
--   DELETE FROM public.account_transactions a
--    USING snap.old_receipts_cash_book_20270159 s
--    WHERE a.id = s.atx_id AND a.tenant_id = s.tenant_id;
-- (account_transactions is hard-deleted; sync_record_delete leaves a
-- tombstone so phones drop the rows too.)

CREATE TEMP TABLE _rcpt ON COMMIT DROP AS
SELECT cp.id, cp.tenant_id, cp.client_id, cp.amount, cp.date
  FROM public.client_payments cp
 WHERE cp.deleted_at IS NULL
   AND COALESCE(cp.amount, 0) > 0
   AND NOT EXISTS (SELECT 1 FROM public.account_transactions a
                    WHERE a.tenant_id = cp.tenant_id AND a.ref_type = 'PAYMENT' AND a.ref_id = cp.id)
   AND NOT EXISTS (SELECT 1 FROM public.account_transactions a
                    WHERE a.tenant_id = cp.tenant_id AND a.ref_type = 'PAYMENT'
                      AND a.ref_id = cp.client_id::text AND a.amount = cp.amount AND a.direction = 'IN');

CREATE TEMP TABLE _before ON COMMIT DROP AS
SELECT (SELECT md5(string_agg(a.id || ':' || a.amount::text || ':' || a.account_id || ':' || a.direction, ',' ORDER BY a.id))
          FROM public.account_transactions a
         WHERE a.tenant_id IN (SELECT tenant_id FROM _rcpt)) AS cash_hash,
       (SELECT md5(string_agg(l.id::text || ':' || l.debit::text || ':' || l.credit::text, ',' ORDER BY l.id))
          FROM public.gl_lines l
         WHERE l.tenant_id IN (SELECT tenant_id FROM _rcpt) AND l.deleted_at IS NULL) AS gl_hash,
       (SELECT md5(string_agg(c.id || ':' || COALESCE(c.outstanding_balance, 0)::text, ',' ORDER BY c.id))
          FROM public.clients c
         WHERE c.tenant_id IN (SELECT tenant_id FROM _rcpt)) AS client_hash;

CREATE TEMP TABLE _acc ON COMMIT DROP AS
SELECT DISTINCT ON (r.tenant_id) r.tenant_id, COALESCE(a.linked_bank_account_id, a.id) AS account_id
  FROM (SELECT DISTINCT tenant_id FROM _rcpt) r
  JOIN public.accounts a ON a.tenant_id = r.tenant_id AND a.deleted_at IS NULL AND a.type = 'CASH'
 ORDER BY r.tenant_id, a.is_default DESC, a.created_at ASC;

DO $pre$
DECLARE
  v_n    int;
  v_hash text;
  v_bad  int;
BEGIN
  IF public.is_restoring() THEN
    RAISE EXCEPTION 'A shop restore is running in this transaction; not posting receipts now';
  END IF;

  SELECT count(*), md5(string_agg(id, ',' ORDER BY id)) INTO v_n, v_hash FROM _rcpt;
  IF v_n <> 10 OR v_hash IS DISTINCT FROM '115fc8ad74a26deaca1f8572ecad921a' THEN
    RAISE EXCEPTION 'Receipt set changed (found %, hash %); re-check before posting', v_n, v_hash;
  END IF;

  IF (SELECT count(DISTINCT tenant_id) FROM _rcpt) <> 1 OR (SELECT count(*) FROM _acc) <> 1 THEN
    RAISE EXCEPTION 'Expected one shop with one live CASH account to post into';
  END IF;

  -- Every row: CASH, a live GL PAYMENT journal naming it, a known customer.
  SELECT count(*) INTO v_bad
    FROM _rcpt r
    JOIN public.client_payments cp ON cp.id = r.id AND cp.tenant_id = r.tenant_id
   WHERE UPPER(COALESCE(cp.payment_method, 'CASH')) <> 'CASH'
      OR NOT EXISTS (SELECT 1 FROM public.clients c WHERE c.id = cp.client_id AND c.tenant_id = cp.tenant_id)
      OR (SELECT count(*) FROM public.gl_journals j
           WHERE j.tenant_id = r.tenant_id AND j.reference_type = 'PAYMENT'
             AND j.reference_id = r.id AND j.deleted_at IS NULL) <> 1;
  IF v_bad <> 0 THEN
    RAISE EXCEPTION '% of the 10 receipts no longer match (method, customer or GL journal); not posting', v_bad;
  END IF;
END
$pre$;

CREATE TABLE snap.old_receipts_cash_book_20270159 AS
SELECT 'ATX-' || substr(md5(r.id || ':20270159'), 1, 12) AS atx_id,
       r.id AS payment_id, r.tenant_id, r.amount, r.date, x.account_id, now() AS taken_at
  FROM _rcpt r JOIN _acc x ON x.tenant_id = r.tenant_id;

INSERT INTO snap.registry (table_name, reason, row_count, expires_at)
VALUES ('old_receipts_cash_book_20270159',
        'rows inserted by 20270159: 10 old cash receipts posted to the cash book (undo source)',
        10, NULL);

INSERT INTO public.account_transactions
  (id, tenant_id, account_id, date, direction, amount, mode, ref_type, ref_id, note)
SELECT s.atx_id, s.tenant_id, s.account_id,
       COALESCE(NULLIF(s.date, '')::date, CURRENT_DATE),
       'IN', s.amount, 'CASH', 'PAYMENT', s.payment_id,
       'Receipt · ' || COALESCE((SELECT c.name FROM public.clients c
                                  JOIN public.client_payments cp ON cp.client_id = c.id
                                 WHERE cp.id = s.payment_id AND cp.tenant_id = s.tenant_id), 'Client')
  FROM snap.old_receipts_cash_book_20270159 s;

DO $post$
DECLARE
  b        record;
  v_left   int;
  v_added  int;
  v_sum_ok boolean;
BEGIN
  SELECT * INTO b FROM _before;

  SELECT count(*) INTO v_left
    FROM _rcpt r
   WHERE NOT EXISTS (SELECT 1 FROM public.account_transactions a
                      WHERE a.tenant_id = r.tenant_id AND a.ref_type = 'PAYMENT' AND a.ref_id = r.id);

  SELECT count(*) INTO v_added
    FROM public.account_transactions a JOIN snap.old_receipts_cash_book_20270159 s
      ON s.atx_id = a.id AND s.tenant_id = a.tenant_id
   WHERE a.amount = s.amount AND a.direction = 'IN' AND a.ref_id = s.payment_id;

  SELECT (SELECT sum(amount) FROM public.account_transactions a
           WHERE a.id IN (SELECT atx_id FROM snap.old_receipts_cash_book_20270159))
       = (SELECT sum(amount) FROM _rcpt) INTO v_sum_ok;

  IF v_left <> 0 OR v_added <> 10 OR NOT v_sum_ok
     -- every OTHER cash-book row of the shop is exactly as before
     OR b.cash_hash IS DISTINCT FROM (SELECT md5(string_agg(a.id || ':' || a.amount::text || ':' || a.account_id || ':' || a.direction, ',' ORDER BY a.id))
                                        FROM public.account_transactions a
                                       WHERE a.tenant_id IN (SELECT tenant_id FROM _rcpt)
                                         AND a.id NOT IN (SELECT atx_id FROM snap.old_receipts_cash_book_20270159))
     OR b.gl_hash IS DISTINCT FROM (SELECT md5(string_agg(l.id::text || ':' || l.debit::text || ':' || l.credit::text, ',' ORDER BY l.id))
                                      FROM public.gl_lines l
                                     WHERE l.tenant_id IN (SELECT tenant_id FROM _rcpt) AND l.deleted_at IS NULL)
     OR b.client_hash IS DISTINCT FROM (SELECT md5(string_agg(c.id || ':' || COALESCE(c.outstanding_balance, 0)::text, ',' ORDER BY c.id))
                                          FROM public.clients c
                                         WHERE c.tenant_id IN (SELECT tenant_id FROM _rcpt)) THEN
    RAISE EXCEPTION 'post-check failed: left %, added %, sum ok %, or another cash-book row / GL / client balance changed',
      v_left, v_added, v_sum_ok;
  END IF;
END
$post$;
