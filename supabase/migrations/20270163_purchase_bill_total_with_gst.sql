-- Purchase bills: the total includes GST, stock is costed before GST
-- ============================================================================
--
-- The owner's decisions (7 Dec 2026), shipped together as ONE change so the
-- stock cost of a GST-registered shop never moves:
--   1. "Prices on the bill are Before GST / With GST" is chosen per bill.
--   2. The bill total includes GST: it is what the shop owes the supplier.
--      So every line's total_amount is its with-GST total, for both choices.
--   3. Stock cost, ONE rule (owner, 7 Dec 2026): a line's stock is costed
--      before GST if and only if that line's GST is posted to 1250 Input GST
--      Receivable (20270165); every other line is costed at the full amount
--      paid, less its round-off. Both sides read the same function,
--      purchase_line_input_gst, so they cannot drift apart. Sale-side COGS
--      (process_sale, FIFO, the costPrice fallback) is not touched;
--      recompute_product_cost stays the only writer of costPrice.
--   7. A round-off of up to Rs 1.00 either way per bill, enforced here.
--
-- Before (production, read 6 Dec 2026):
--   process_purchase   total_amount = the line amount the app sent. A Before
--                      GST line sent the amount before GST, so the supplier
--                      was owed less than the bill by the GST.
--                      Stock cost = total_amount / quantity.
--   edit_purchase      stock cost = the per-unit cost the app sent
--                      (p_unit_cost; the web sends total / quantity).
--   0 of 364 live purchase lines carry GST, so no saved bill moves.
--
-- After:
--   process_purchase   +p_round_off, +p_prices_include_gst (last, DEFAULT
--                      NULL). Stock cost = purchase_line_stock_amount(line)
--                      / qty = total_amount - round_off - the line's input
--                      GST, where the input GST (purchase_line_input_gst) is
--                      its GST only when the line was saved by an app that
--                      asked "Prices on the bill are" (prices_include_gst
--                      NOT NULL), the server's verdict says ITC is claimable
--                      (itc_eligible, i.e. a REGULAR shop and a supplier
--                      with a valid GSTIN) and total > 0; else 0.
--                      For a claimable Before GST line that is the amount
--                      typed, exactly what total_amount was before: the cost
--                      is identical (proved in
--                      supabase/tests/purchase_gst_cost_test.sql). A line
--                      from an app that does not send p_prices_include_gst
--                      (older desktop, phone, cached web) has no input GST
--                      and no round-off, so it costs total_amount / quantity,
--                      production's rule, to the digit.
--                      When the app sends p_prices_include_gst it must send a
--                      consistent line: total = taxable + GST (+ round-off),
--                      else PURCHASE_TOTAL_MISMATCH. An app that sends no
--                      p_prices_include_gst (older builds, cached web) is
--                      checked exactly as before.
--   edit_purchase      +p_round_off, +p_prices_include_gst. A line saved with
--                      prices_include_gst is costed here from what was saved
--                      (purchase_line_stock_amount / qty, to 4 places),
--                      whatever the app sent; a line without it keeps
--                      today's rule (the app's p_unit_cost). A line saved with
--                      prices_include_gst is refused to an app that sends tax
--                      but no p_prices_include_gst (PURCHASE_EDIT_NEEDS_UPDATE):
--                      an older app would read its with-GST total as a price
--                      before GST and add the GST again.
--   edit_purchase_bill same signature; passes each line's round_off and
--                      prices_include_gst keys through, and refuses a bill
--                      whose round-offs add to more than 1.00 either way.
--   purchases          +prices_include_gst boolean, round_off numeric(6,2)
--                      (production already has round_off, DEFAULT 0, all 0: taken over)
--                      (CHECK abs <= 1.00).
--
-- Not changed here: the cash book (post_purchase_to_ledger) and the GL
-- (gl_post_purchases) post total_amount, so they now post the with-GST total,
-- which is what was paid or is owed. 20270165 (apply straight after) moves
-- purchase_line_input_gst's amount out of Inventory (1200) into 1250, so for
-- every line 1200 = quantity x unit cost + round-off.
--
-- Callers of the two changed signatures (every one passes parameters by name,
-- so the new trailing defaults change nothing for them):
--   process_purchase  web usePurchases.add (+ desktop offline outbox replay),
--                     phone purchases_screen (rpcOnlineOrQueue + its replay),
--                     edit_purchase_bill's added lines (web), demo re-seed
--                     script (scripts/demo-reseed/03_seed_window.sql).
--   edit_purchase     edit_purchase_bill only (web usePurchases.editPurchase
--                     is unused by any screen; phone purchase_bill.dart goes
--                     through edit_purchase_bill).
--
-- Guards: md5 of every function body this builds on, as production had it;
-- exactly one overload of each; the new columns absent; grants kept exactly
-- (authenticated + service_role); the two new helpers closed to apps; a
-- self-check at the end. No new trigger.
--
-- Rollback: re-run the 6 Dec bodies (supabase/tests/prod_bodies_20261206/)
-- with their old signatures after DROPping the new ones, then
--   (20270165 first: it calls purchase_line_input_gst)
--   DROP FUNCTION public.purchase_line_stock_amount(purchases);
--   DROP FUNCTION public.purchase_line_input_gst(purchases);
--   ALTER TABLE public.purchases DROP CONSTRAINT purchases_round_off_limit, DROP COLUMN prices_include_gst;
--   (round_off was already on production and dev before this, DEFAULT 0: keep it;
--    set back any non-zero values first: UPDATE public.purchases SET round_off = 0 WHERE round_off <> 0;)

CREATE OR REPLACE FUNCTION pg_temp.pgst_swap(p_src text, p_from text, p_to text, p_what text)
RETURNS text LANGUAGE plpgsql AS $f$
DECLARE n int;
BEGIN
  n := (length(p_src) - length(replace(p_src, p_from, ''))) / NULLIF(length(p_from), 0);
  IF n IS DISTINCT FROM 1 THEN
    RAISE EXCEPTION 'anchor "%" found % times, expected exactly once', p_what, COALESCE(n, 0);
  END IF;
  RETURN replace(p_src, p_from, p_to);
END
$f$;

DO $guard$
DECLARE r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('process_purchase', 'public.process_purchase(text,text,numeric,numeric,text,text,text,text,text,uuid,uuid,text,numeric,numeric,numeric,numeric,numeric,numeric,boolean,text,text)', '01c22484b9bc9d16008b1706a7442d30'),
    ('edit_purchase', 'public.edit_purchase(text,uuid,text,text,numeric,numeric,numeric,text,text,text,text,text,numeric,numeric,numeric,numeric,numeric,boolean,text,text)', '72839ded1200578ea657b2b00d8c77d8'),
    ('edit_purchase_bill', 'public.edit_purchase_bill(uuid,text,text,text,text,text,jsonb,text,text)', 'b0d618a04e5043352f1149c6c93656b7'),
    ('purchase_line_tax_verdict', 'public.purchase_line_tax_verdict(uuid,text,numeric,numeric,numeric,numeric,numeric,numeric,boolean,text)', 'ee2761e3dd52995fbfbe32f5b1d59e61'),
    ('recompute_product_cost', 'public.recompute_product_cost(uuid,text)', '53abaabb5019d66ba24ef528b704c147'),
    ('recost_purchase_batches', 'public.recost_purchase_batches(text,numeric,uuid)', '4be4d542c1d1cacd498bb73b87d6cd38'),
    ('is_restoring', 'public.is_restoring()', '3f9de2eeb72c30a9cd1e013c65703ad8')
  ) AS t(name, sig, def_md5) LOOP
    IF to_regprocedure(r.sig) IS NULL THEN
      RAISE EXCEPTION '% is missing (signature %)', r.name, r.sig;
    END IF;
    IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = r.name) <> 1 THEN
      RAISE EXCEPTION '% has more than one overload; drop the stray one first', r.name;
    END IF;
    IF md5(pg_get_functiondef(to_regprocedure(r.sig))) <> r.def_md5 THEN
      RAISE EXCEPTION '% is not the body production had on 6 Dec 2026 (md5 of pg_get_functiondef differs)', r.name;
    END IF;
  END LOOP;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'purchases'
               AND column_name = 'prices_include_gst') THEN
    RAISE EXCEPTION 'purchases.prices_include_gst already exists: this migration has run, or something else added it';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'purchases_round_off_limit'
               AND conrelid = 'public.purchases'::regclass) THEN
    RAISE EXCEPTION 'purchases_round_off_limit already exists: this migration has run';
  END IF;
  -- Production (and dev) already carry an unused purchases.round_off
  -- numeric(6,2) DEFAULT 0, every value 0. Take it over only if it is exactly
  -- that type and holds nothing but 0 / NULL; anything else is someone's data.
  IF EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid = 'public.purchases'::regclass
               AND attname = 'round_off' AND NOT attisdropped) THEN
    IF (SELECT format_type(atttypid, atttypmod) FROM pg_attribute
         WHERE attrelid = 'public.purchases'::regclass AND attname = 'round_off' AND NOT attisdropped) <> 'numeric(6,2)' THEN
      RAISE EXCEPTION 'purchases.round_off exists but is not numeric(6,2)';
    END IF;
    IF EXISTS (SELECT 1 FROM public.purchases WHERE COALESCE(round_off, 0) <> 0) THEN
      RAISE EXCEPTION 'purchases.round_off exists and holds values other than 0: not taking it over';
    END IF;
  END IF;
  IF EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace
               AND proname IN ('purchase_line_stock_amount', 'purchase_line_input_gst', 'shop_gst_registration')) THEN
    RAISE EXCEPTION 'purchase_line_stock_amount, purchase_line_input_gst or shop_gst_registration already exists';
  END IF;
END
$guard$;

-- ── the two columns ─────────────────────────────────────────────────────────
-- round_off may already be there (see the guard): IF NOT EXISTS, then the
-- limit as its own constraint either way.
ALTER TABLE public.purchases
  ADD COLUMN prices_include_gst boolean,
  ADD COLUMN IF NOT EXISTS round_off numeric(6,2);
ALTER TABLE public.purchases
  ADD CONSTRAINT purchases_round_off_limit CHECK (round_off IS NULL OR abs(round_off) <= 1.00);

COMMENT ON COLUMN public.purchases.prices_include_gst IS
  'The bill''s "Prices on the bill are": true With GST, false Before GST, NULL saved by an app that did not ask (or a shop with no GST fields). total_amount is the with-GST line total either way (20270163).';
COMMENT ON COLUMN public.purchases.round_off IS
  'The bill''s round-off, on the one line that carries it; included in that line''s total_amount, never in its stock cost. A bill''s round-offs add to at most 1.00 either way.';

-- ── the ONE rule: which GST on a line is claimed back ──────────────────────
-- Shared by the stock cost (below) and the GL split to 1250 (20270165), so a
-- line is costed before GST exactly when its GST leaves Inventory.
CREATE FUNCTION public.purchase_line_input_gst(p public.purchases)
RETURNS numeric
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
-- purchase_bill_total_with_gst (20270163). The GST on this line that the shop
-- claims back as input tax credit, else 0. Only a line saved by an app that
-- asked "Prices on the bill are" (its total holds the GST), whose saved
-- verdict says ITC is claimable (a REGULAR shop, a supplier with a valid
-- GSTIN: purchase_line_tax_verdict), with a positive total. Never more than
-- the total.
SELECT CASE
         WHEN COALESCE(p.total_amount, 0) > 0
          AND p.prices_include_gst IS NOT NULL
          AND p.itc_eligible IS TRUE
         THEN LEAST(p.total_amount, GREATEST(0, ROUND(COALESCE(p.cgst_amount, 0) + COALESCE(p.sgst_amount, 0)
                                                      + COALESCE(p.igst_amount, 0), 2)))
         ELSE 0
       END
$function$;

-- ── the amount a line's stock is costed on ──────────────────────────────────
CREATE FUNCTION public.purchase_line_stock_amount(p public.purchases)
RETURNS numeric
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
-- purchase_bill_total_with_gst (20270163). Divided by the quantity by the
-- caller. What the line paid, less its round-off, less the GST claimed back
-- (purchase_line_input_gst): before GST when the GST goes to 1250, the full
-- amount paid otherwise. A line with no input GST and no round-off (every
-- line an older app saves) costs total_amount, production's rule.
SELECT COALESCE(p.total_amount, 0) - COALESCE(p.round_off, 0) - public.purchase_line_input_gst(p)
$function$;

REVOKE ALL ON FUNCTION public.purchase_line_input_gst(purchases) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.purchase_line_stock_amount(purchases) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.purchase_line_input_gst(purchases) TO service_role;
GRANT EXECUTE ON FUNCTION public.purchase_line_stock_amount(purchases) TO service_role;

-- ── process_purchase ────────────────────────────────────────────────────────
DO $pp$
DECLARE
  v_old regprocedure := 'public.process_purchase(text,text,numeric,numeric,text,text,text,text,text,uuid,uuid,text,numeric,numeric,numeric,numeric,numeric,numeric,boolean,text,text)';
  v_def text;
BEGIN
  v_def := pg_get_functiondef(v_old);
  v_def := pg_temp.pgst_swap(v_def,
    'p_place_of_supply text DEFAULT NULL::text)',
    'p_place_of_supply text DEFAULT NULL::text, p_round_off numeric DEFAULT NULL::numeric, p_prices_include_gst boolean DEFAULT NULL::boolean)',
    'process_purchase: last parameter');
  v_def := pg_temp.pgst_swap(v_def,
    E'  v_itc BOOLEAN;\nBEGIN',
    E'  v_itc BOOLEAN;\n  v_stock_amount NUMERIC;\n  v_bill_round NUMERIC;\n  v_line public.purchases;\nBEGIN',
    'process_purchase: declarations');
  v_def := pg_temp.pgst_swap(v_def,
    '    IF p_taxable_amount > COALESCE(p_total_amount, 0) + 0.05 THEN',
    '    IF p_taxable_amount > COALESCE(p_total_amount, 0) - COALESCE(p_round_off, 0) + 0.05 THEN',
    'process_purchase: taxable no more than the line');
  v_def := pg_temp.pgst_swap(v_def,
    E'  -- product_id dropped from this INSERT: linked_product_id is the only\n',
    E'  -- purchase_bill_total_with_gst (20270163): the round-off, and a line from\n'
    '  -- an app that knows "Prices on the bill are" must add up: its total is\n'
    '  -- the taxable value plus the GST (plus the round-off it carries).\n'
    '  IF p_round_off IS NOT NULL AND abs(p_round_off) > 1.00 THEN\n'
    '    RAISE EXCEPTION ''PURCHASE_ROUND_OFF_TOO_BIG: a bill''''s round-off can be at most 1.00 either way (got %)'', p_round_off;\n'
    '  END IF;\n'
    '  IF v_has_tax AND p_prices_include_gst IS NOT NULL\n'
    '     AND abs(COALESCE(p_total_amount, 0) - COALESCE(p_round_off, 0) - (round(p_taxable_amount, 2) + v_tax)) > 0.05 THEN\n'
    '    RAISE EXCEPTION ''PURCHASE_TOTAL_MISMATCH: line total % is not its taxable value % plus GST %'', p_total_amount, p_taxable_amount, v_tax;\n'
    '  END IF;\n\n'
    '  -- product_id dropped from this INSERT: linked_product_id is the only\n',
    'process_purchase: checks before the insert');
  v_def := pg_temp.pgst_swap(v_def,
    E'itc_eligible, supplier_gstin, place_of_supply\n  )\n  VALUES (',
    E'itc_eligible, supplier_gstin, place_of_supply, prices_include_gst, round_off\n  )\n  VALUES (',
    'process_purchase: insert columns');
  v_def := pg_temp.pgst_swap(v_def,
    E'    CASE WHEN v_has_tax THEN NULLIF(trim(p_place_of_supply), '''') END\n  );',
    E'    CASE WHEN v_has_tax THEN NULLIF(trim(p_place_of_supply), '''') END,\n'
    '    p_prices_include_gst,\n'
    '    NULLIF(round(COALESCE(p_round_off, 0), 2), 0)\n  );',
    'process_purchase: insert values');
  v_def := pg_temp.pgst_swap(v_def,
    E'    -- Stock cost: the line amount as sent, per unit. Unchanged by the tax.\n'
    '    v_unit_cost := p_total_amount::numeric / p_quantity::numeric;',
    E'    -- Stock cost, per unit (20270163), from the line as saved: before GST\n'
    '    -- exactly when its GST is claimed back (purchase_line_input_gst, the\n'
    '    -- rule the GL split uses), else what it paid; never the round-off. A\n'
    '    -- line from an older app (no basis, no round-off) costs total_amount, as\n'
    '    -- before.\n'
    '    SELECT * INTO v_line FROM public.purchases WHERE id = p_id AND tenant_id = v_tenant_id;\n'
    '    v_stock_amount := public.purchase_line_stock_amount(v_line);\n'
    '    v_unit_cost := v_stock_amount::numeric / p_quantity::numeric;',
    'process_purchase: stock cost');
  v_def := pg_temp.pgst_swap(v_def,
    E'  IF p_product_id IS NOT NULL AND p_quantity > 0 THEN\n',
    E'  -- A bill''s round-offs add to at most 1.00 either way (20270163).\n'
    '  IF COALESCE(p_round_off, 0) <> 0 THEN\n'
    '    SELECT COALESCE(sum(b.round_off), 0) INTO v_bill_round\n'
    '      FROM public.purchases b\n'
    '     WHERE b.tenant_id = v_tenant_id AND b.deleted_at IS NULL\n'
    '       AND b.bill_id = (SELECT n.bill_id FROM public.purchases n WHERE n.id = p_id AND n.tenant_id = v_tenant_id);\n'
    '    IF abs(v_bill_round) > 1.00 THEN\n'
    '      RAISE EXCEPTION ''PURCHASE_ROUND_OFF_TOO_BIG: this bill''''s round-off would be % (at most 1.00 either way)'', v_bill_round;\n'
    '    END IF;\n'
    '  END IF;\n\n'
    '  IF p_product_id IS NOT NULL AND p_quantity > 0 THEN\n',
    'process_purchase: bill round-off');

  DROP FUNCTION public.process_purchase(text,text,numeric,numeric,text,text,text,text,text,uuid,uuid,text,numeric,numeric,numeric,numeric,numeric,numeric,boolean,text,text);
  EXECUTE v_def;
END
$pp$;

-- ── edit_purchase ───────────────────────────────────────────────────────────
DO $ep$
DECLARE
  v_old regprocedure := 'public.edit_purchase(text,uuid,text,text,numeric,numeric,numeric,text,text,text,text,text,numeric,numeric,numeric,numeric,numeric,boolean,text,text)';
  v_def text;
BEGIN
  v_def := pg_get_functiondef(v_old);
  v_def := pg_temp.pgst_swap(v_def,
    'p_place_of_supply text DEFAULT NULL::text)',
    'p_place_of_supply text DEFAULT NULL::text, p_round_off numeric DEFAULT NULL::numeric, p_prices_include_gst boolean DEFAULT NULL::boolean)',
    'edit_purchase: last parameter');
  v_def := pg_temp.pgst_swap(v_def,
    E'  v_t            record;\nBEGIN',
    E'  v_t            record;\n'
    '  v_old_round    numeric;\n'
    '  v_old_basis    boolean;\n'
    '  v_round        numeric;\n'
    '  v_after        public.purchases;\n'
    '  v_cost         numeric;\nBEGIN',
    'edit_purchase: declarations');
  v_def := pg_temp.pgst_swap(v_def,
    E'  SELECT total_amount, payment_type, supplier_id, quantity, linked_product_id, date::date\n'
    '    INTO v_old_total, v_old_type, v_old_supplier, v_old_qty, v_old_product, v_old_date\n',
    E'  SELECT total_amount, payment_type, supplier_id, quantity, linked_product_id, date::date,\n'
    '         round_off, prices_include_gst\n'
    '    INTO v_old_total, v_old_type, v_old_supplier, v_old_qty, v_old_product, v_old_date,\n'
    '         v_old_round, v_old_basis\n',
    'edit_purchase: read the line');
  v_def := pg_temp.pgst_swap(v_def,
    E'  -- Tax sent: checked and saved. None sent: the saved tax stays as it is.\n',
    E'  -- purchase_bill_total_with_gst (20270163). Round-off: NULL keeps what the\n'
    '  -- line was saved with.\n'
    '  IF p_round_off IS NOT NULL AND abs(p_round_off) > 1.00 THEN\n'
    '    RAISE EXCEPTION ''PURCHASE_ROUND_OFF_TOO_BIG: a bill''''s round-off can be at most 1.00 either way (got %)'', p_round_off;\n'
    '  END IF;\n'
    '  v_round := COALESCE(p_round_off, v_old_round, 0);\n'
    '  -- A line saved by an app that asked "Prices on the bill are" is re-taxed\n'
    '  -- only by one that asks too: an older app would read its with-GST total\n'
    '  -- as a price before GST and add the GST again.\n'
    '  IF v_old_basis IS NOT NULL AND p_prices_include_gst IS NULL\n'
    '     AND (p_tax_rate IS NOT NULL OR p_taxable_amount IS NOT NULL) THEN\n'
    '    RAISE EXCEPTION ''PURCHASE_EDIT_NEEDS_UPDATE: this bill was saved with its GST worked out by a newer app; update the app to edit it'';\n'
    '  END IF;\n\n'
    '  -- Tax sent: checked and saved. None sent: the saved tax stays as it is.\n',
    'edit_purchase: round-off and basis');
  v_def := pg_temp.pgst_swap(v_def,
    E'    p_tenant_id, p_supplier_id, p_total_amount, p_taxable_amount, p_tax_rate,\n',
    E'    p_tenant_id, p_supplier_id, p_total_amount - v_round, p_taxable_amount, p_tax_rate,\n',
    'edit_purchase: verdict on the line less its round-off');
  v_def := pg_temp.pgst_swap(v_def,
    E'  UPDATE public.purchases\n     SET linked_product_id = p_product_id,\n',
    E'  IF v_t.has_tax AND p_prices_include_gst IS NOT NULL\n'
    '     AND abs(COALESCE(p_total_amount, 0) - v_round - (round(p_taxable_amount, 2)\n'
    '             + COALESCE(p_cgst_amount, 0) + COALESCE(p_sgst_amount, 0) + COALESCE(p_igst_amount, 0))) > 0.05 THEN\n'
    '    RAISE EXCEPTION ''PURCHASE_TOTAL_MISMATCH: line total % is not its taxable value % plus GST'', p_total_amount, p_taxable_amount;\n'
    '  END IF;\n\n'
    '  UPDATE public.purchases\n     SET linked_product_id = p_product_id,\n',
    'edit_purchase: consistent line');
  v_def := pg_temp.pgst_swap(v_def,
    E'         notes             = p_notes,\n',
    E'         notes             = p_notes,\n'
    '         round_off         = CASE WHEN p_round_off IS NULL THEN round_off ELSE NULLIF(round(p_round_off, 2), 0) END,\n'
    '         prices_include_gst = COALESCE(p_prices_include_gst, prices_include_gst),\n',
    'edit_purchase: save round-off and basis');
  v_def := pg_temp.pgst_swap(v_def,
    E'  IF COALESCE(p_unit_cost,0) > 0 THEN\n'
    '    PERFORM public.recost_purchase_batches(p_purchase_id, p_unit_cost, p_tenant_id);\n'
    '  END IF;\n',
    E'  -- Stock cost (20270163). A line saved with "Prices on the bill are" is\n'
    '  -- costed here from what was just saved, by the rule a new purchase uses\n'
    '  -- (purchase_line_stock_amount), to 4 places, whatever the app sent. A\n'
    '  -- line without it (older apps) keeps the rule it had: the per-unit cost\n'
    '  -- the app sends.\n'
    '  SELECT * INTO v_after\n'
    '    FROM public.purchases WHERE id = p_purchase_id AND tenant_id = p_tenant_id;\n'
    '  IF COALESCE(p_quantity, 0) > 0 AND v_after.prices_include_gst IS NOT NULL THEN\n'
    '    v_cost := ROUND(public.purchase_line_stock_amount(v_after) / p_quantity, 4);\n'
    '    IF EXISTS (SELECT 1 FROM public.product_batches\n'
    '                WHERE purchase_id = p_purchase_id AND tenant_id = p_tenant_id\n'
    '                  AND unit_cost IS DISTINCT FROM v_cost) THEN\n'
    '      PERFORM public.recost_purchase_batches(p_purchase_id, v_cost, p_tenant_id);\n'
    '    END IF;\n'
    '  ELSIF COALESCE(p_unit_cost,0) > 0 THEN\n'
    '    PERFORM public.recost_purchase_batches(p_purchase_id, p_unit_cost, p_tenant_id);\n'
    '  END IF;\n',
    'edit_purchase: stock cost');

  DROP FUNCTION public.edit_purchase(text,uuid,text,text,numeric,numeric,numeric,text,text,text,text,text,numeric,numeric,numeric,numeric,numeric,boolean,text,text);
  EXECUTE v_def;
END
$ep$;

-- ── edit_purchase_bill (same signature) ─────────────────────────────────────
DO $eb$
DECLARE v_def text;
BEGIN
  v_def := pg_get_functiondef('public.edit_purchase_bill(uuid,text,text,text,text,text,jsonb,text,text)'::regprocedure);
  v_def := pg_temp.pgst_swap(v_def,
    E'      p_place_of_supply:= NULLIF(v_line->>''place_of_supply'','''')\n    );',
    E'      p_place_of_supply:= NULLIF(v_line->>''place_of_supply'',''''),\n'
    '      -- 20270163: the bill''s choice and the round-off on the line that\n'
    '      -- carries it. Not sent (older apps): kept as saved.\n'
    '      p_round_off      := NULLIF(v_line->>''round_off'','''')::numeric,\n'
    '      p_prices_include_gst := NULLIF(v_line->>''prices_include_gst'','''')::boolean\n    );',
    'edit_purchase_bill: pass round-off and basis');
  v_def := pg_temp.pgst_swap(v_def,
    E'  RETURN jsonb_build_object(''bill_id'', p_bill_id, ''lines_updated'', v_count);',
    E'  -- A bill''s round-offs add to at most 1.00 either way (20270163).\n'
    '  IF abs((SELECT COALESCE(sum(round_off), 0) FROM public.purchases\n'
    '           WHERE tenant_id = p_tenant_id AND bill_id = p_bill_id AND deleted_at IS NULL)) > 1.00 THEN\n'
    '    RAISE EXCEPTION ''PURCHASE_ROUND_OFF_TOO_BIG: this bill''''s round-offs add to more than 1.00 either way'';\n'
    '  END IF;\n\n'
    '  RETURN jsonb_build_object(''bill_id'', p_bill_id, ''lines_updated'', v_count);',
    'edit_purchase_bill: bill round-off');
  EXECUTE v_def;
END
$eb$;

-- Grants exactly as production had them on 6 Dec 2026: signed-in apps and
-- the service role, nobody else. (A re-created function starts with EXECUTE
-- for PUBLIC.)
REVOKE ALL ON FUNCTION public.process_purchase(text,text,numeric,numeric,text,text,text,text,text,uuid,uuid,text,numeric,numeric,numeric,numeric,numeric,numeric,boolean,text,text,numeric,boolean) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.edit_purchase(text,uuid,text,text,numeric,numeric,numeric,text,text,text,text,text,numeric,numeric,numeric,numeric,numeric,boolean,text,text,numeric,boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.process_purchase(text,text,numeric,numeric,text,text,text,text,text,uuid,uuid,text,numeric,numeric,numeric,numeric,numeric,numeric,boolean,text,text,numeric,boolean) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.edit_purchase(text,uuid,text,text,numeric,numeric,numeric,text,text,text,text,text,numeric,numeric,numeric,numeric,numeric,boolean,text,text,numeric,boolean) TO authenticated, service_role;

-- ── what was meant is what landed ───────────────────────────────────────────
DO $post$
DECLARE
  r record;
  v_src text;
  v_p public.purchases;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('process_purchase', 'public.process_purchase(text,text,numeric,numeric,text,text,text,text,text,uuid,uuid,text,numeric,numeric,numeric,numeric,numeric,numeric,boolean,text,text,numeric,boolean)', true),
    ('edit_purchase', 'public.edit_purchase(text,uuid,text,text,numeric,numeric,numeric,text,text,text,text,text,numeric,numeric,numeric,numeric,numeric,boolean,text,text,numeric,boolean)', true),
    ('edit_purchase_bill', 'public.edit_purchase_bill(uuid,text,text,text,text,text,jsonb,text,text)', true),
    ('purchase_line_input_gst', 'public.purchase_line_input_gst(purchases)', false),
    ('purchase_line_stock_amount', 'public.purchase_line_stock_amount(purchases)', false)
  ) AS t(name, sig, app_callable) LOOP
    IF to_regprocedure(r.sig) IS NULL THEN
      RAISE EXCEPTION '% did not land with signature %', r.name, r.sig;
    END IF;
    IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = r.name) <> 1 THEN
      RAISE EXCEPTION '% has more than one overload', r.name;
    END IF;
    IF NOT (SELECT prosecdef FROM pg_proc WHERE oid = to_regprocedure(r.sig)) THEN
      RAISE EXCEPTION '% lost SECURITY DEFINER', r.name;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE oid = to_regprocedure(r.sig) AND proconfig @> ARRAY['search_path=public']) THEN
      RAISE EXCEPTION '% lost its search_path', r.name;
    END IF;
    IF has_function_privilege('anon', to_regprocedure(r.sig), 'EXECUTE')
       OR EXISTS (SELECT 1 FROM pg_proc p, aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a
                   WHERE p.oid = to_regprocedure(r.sig) AND a.grantee = 0) THEN
      RAISE EXCEPTION '% is callable by PUBLIC or anon', r.name;
    END IF;
    IF has_function_privilege('authenticated', to_regprocedure(r.sig), 'EXECUTE') IS DISTINCT FROM r.app_callable THEN
      RAISE EXCEPTION '% has the wrong EXECUTE for signed-in apps (want %)', r.name, r.app_callable;
    END IF;
  END LOOP;

  SELECT prosrc INTO v_src FROM pg_proc WHERE proname = 'process_purchase' AND pronamespace = 'public'::regnamespace;
  IF position('v_stock_amount := public.purchase_line_stock_amount(v_line);' IN v_src) = 0
     OR position('p_total_amount::numeric / p_quantity::numeric' IN v_src) > 0
     OR position('PURCHASE_ROUND_OFF_TOO_BIG' IN v_src) = 0
     OR position('PURCHASE_TOTAL_MISMATCH' IN v_src) = 0
     OR position('NOT COALESCE(p_tenant_id = public.current_tenant_id(), false)' IN v_src) = 0 THEN
    RAISE EXCEPTION 'process_purchase did not get its new cost, round-off and total checks, or lost its shop check';
  END IF;
  SELECT prosrc INTO v_src FROM pg_proc WHERE proname = 'edit_purchase' AND pronamespace = 'public'::regnamespace;
  IF position('v_cost := ROUND(public.purchase_line_stock_amount(v_after) / p_quantity, 4);' IN v_src) = 0
     OR position('v_after.prices_include_gst IS NOT NULL' IN v_src) = 0
     OR position('PURCHASE_EDIT_NEEDS_UPDATE' IN v_src) = 0
     OR position('COALESCE(p_tenant_id = current_tenant_id(), false)' IN v_src) = 0
     OR position('public.reconcile_purchase_money(' IN v_src) = 0 THEN
    RAISE EXCEPTION 'edit_purchase did not get its new cost rule, or lost its shop check or money reconcile';
  END IF;
  SELECT prosrc INTO v_src FROM pg_proc WHERE proname = 'edit_purchase_bill' AND pronamespace = 'public'::regnamespace;
  IF position('p_prices_include_gst := NULLIF(v_line->>''prices_include_gst'','''')::boolean' IN v_src) = 0
     OR position('NOT COALESCE(p_tenant_id = public.current_tenant_id(), false)' IN v_src) = 0 THEN
    RAISE EXCEPTION 'edit_purchase_bill does not pass the new keys, or lost its shop check';
  END IF;

  -- ONE rule: the stock cost is what was paid less the round-off less
  -- exactly the GST purchase_line_input_gst says is claimed back, and
  -- nothing else decides it (20270165's GL split reads the same function).
  SELECT prosrc INTO v_src FROM pg_proc WHERE oid = 'public.purchase_line_stock_amount(purchases)'::regprocedure;
  IF position('public.purchase_line_input_gst(p)' IN v_src) = 0
     OR position('itc_eligible' IN v_src) > 0 OR position('prices_include_gst' IN v_src) > 0 THEN
    RAISE EXCEPTION 'purchase_line_stock_amount does not take its GST from purchase_line_input_gst alone';
  END IF;
  -- The rule on made-up lines: reads only, writes nothing.
  v_p := NULL;
  v_p.total_amount := 1180.40; v_p.round_off := 0.40; v_p.cgst_amount := 90; v_p.sgst_amount := 90; v_p.igst_amount := 0;
  v_p.prices_include_gst := false; v_p.itc_eligible := true;           -- claimed: before GST
  IF public.purchase_line_input_gst(v_p) <> 180 OR public.purchase_line_stock_amount(v_p) <> 1000 THEN
    RAISE EXCEPTION 'a claimable line is not costed before GST: input % stock %', public.purchase_line_input_gst(v_p), public.purchase_line_stock_amount(v_p);
  END IF;
  v_p.itc_eligible := false;                                           -- not claimable: what was paid
  IF public.purchase_line_input_gst(v_p) <> 0 OR public.purchase_line_stock_amount(v_p) <> 1180 THEN
    RAISE EXCEPTION 'a line that cannot claim its GST is not costed at what was paid';
  END IF;
  v_p.itc_eligible := true; v_p.prices_include_gst := NULL; v_p.round_off := NULL;   -- older app
  IF public.purchase_line_input_gst(v_p) <> 0 OR public.purchase_line_stock_amount(v_p) <> v_p.total_amount THEN
    RAISE EXCEPTION 'a line from an older app is not costed at total_amount';
  END IF;
  v_p.prices_include_gst := true; v_p.total_amount := -50;             -- negative line
  IF public.purchase_line_input_gst(v_p) <> 0 THEN
    RAISE EXCEPTION 'a negative line claims GST';
  END IF;

  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'purchases_round_off_limit'
                   AND conrelid = 'public.purchases'::regclass) THEN
    RAISE EXCEPTION 'purchases_round_off_limit is missing';
  END IF;
END
$post$;
