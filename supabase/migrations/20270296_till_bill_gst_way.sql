-- ============================================================================
-- A till bill is booked by the GST way it was made in
-- ============================================================================
--
-- till_process_sale took the GST way from the shop's settings at the moment the
-- bill ARRIVES. A bill made offline before the setting was changed then came to
-- another total than the customer paid.
--
-- p_bill takes one more optional key:
--     tax_mode   EXCLUSIVE | INCLUSIVE | NONE   the way the till made the bill in
-- Anything else: TILL_BILL_INVALID. Missing: the shop's setting, as before.
--
--   * The totals are worked out in the bill's way, and it is kept on the bill
--     (sales.gst_mode, 20270295), so a return of it goes by it too.
--   * When it is not the shop's way at that moment the bill is booked all the same
--     and flagged for the owner: GST_SETTING_CHANGED (sold_in, shop_now).
--
-- Not changed: the ledger and the P&L still split out the GST by the shop's
-- setting of today, for this bill as for every other.
--
-- After 20270295. Before 20270254, which puts a pattern in place of the list of kinds: after it
-- this file (and 20270291) refuses. Either order with 20270291 and 20270293.
-- No signature changes. One transaction.
-- Undo: supabase/tests/till_bill_gst_way_undo.sql
-- ============================================================================
DO $patch$
DECLARE
  v_fn  regprocedure := to_regprocedure('public.till_process_sale(jsonb)');
  v_def text;
  v_chk text := (SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid = 'public.till_bill_exceptions'::regclass AND conname = 'till_bill_exceptions_kind_check');
  i int;
  a text[][] := ARRAY[
    [E'  v_mode      text;\n',
     $n$  v_mode      text;
  v_shop_mode text;   -- 20270296
$n$],
    [E'    v_mode  := COALESCE(v_mode, ''EXCLUSIVE'');\n',
     $n$    v_mode  := COALESCE(v_mode, 'EXCLUSIVE');
    -- 20270296: the way the till made the bill in, when it says so
    v_shop_mode := v_mode;
    IF p_bill ->> 'tax_mode' IS NOT NULL THEN
      v_mode := p_bill ->> 'tax_mode';
      IF v_mode NOT IN ('EXCLUSIVE', 'INCLUSIVE', 'NONE') THEN
        RAISE EXCEPTION 'TILL_BILL_INVALID: tax_mode must be EXCLUSIVE, INCLUSIVE or NONE' USING ERRCODE = 'invalid_parameter_value';
      END IF;
      IF v_mode <> v_shop_mode THEN
        v_flags := v_flags || jsonb_build_object('kind', 'GST_SETTING_CHANGED',
          'message', 'The shop''s GST setting is not the one this bill was made in; the bill was booked as it was made',
          'detail', jsonb_build_object('sold_in', v_mode, 'shop_now', v_shop_mode));
      END IF;
    END IF;
$n$],
    [E'    -- The cash handed over, as the web''s follow-up writes it.\n',
     $n$    -- 20270296: the way is kept on the bill; a return goes by it
    UPDATE public.sales SET gst_mode = v_mode
     WHERE id = v_sale_id AND tenant_id = v_tenant AND p_bill ->> 'tax_mode' IS NOT NULL AND gst_mode IS DISTINCT FROM v_mode;

    -- The cash handed over, as the web's follow-up writes it.
$n$]];
BEGIN
  PERFORM set_config('lock_timeout', '5s', true);
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_fn) IS DISTINCT FROM 'ccec70cba72f98a9a58e160d3b12b51b' THEN
    RAISE EXCEPTION '20270296: till_process_sale is not the body this was written against; nothing changed';
  END IF;
  IF to_regprocedure('public.sale_gst_way(text,uuid)') IS NULL THEN
    RAISE EXCEPTION '20270296: apply 20270295 first; nothing changed';
  END IF;
  IF v_chk IS NULL OR v_chk !~ '\]\)\)\)$' THEN
    RAISE EXCEPTION '20270296: the list of kinds is not as expected; nothing changed';
  END IF;

  ALTER TABLE public.till_bill_exceptions DROP CONSTRAINT till_bill_exceptions_kind_check;
  EXECUTE 'ALTER TABLE public.till_bill_exceptions ADD CONSTRAINT till_bill_exceptions_kind_check '
    || regexp_replace(v_chk, '\]\)\)\)$', ', ''GST_SETTING_CHANGED''::text])))');

  v_def := pg_get_functiondef(v_fn);
  FOR i IN 1 .. array_length(a, 1) LOOP
    IF (length(v_def) - length(replace(v_def, a[i][1], ''))) / length(a[i][1]) <> 1 THEN
      RAISE EXCEPTION '20270296: anchor % not found exactly once; nothing changed', i;
    END IF;
    v_def := replace(v_def, a[i][1], a[i][2]);
  END LOOP;
  EXECUTE v_def;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_fn) <> 'a3c19f472791e86103be2f0fdf845a78' THEN
    RAISE EXCEPTION '20270296: till_process_sale did not come out as expected; nothing changed';
  END IF;
END
$patch$;
