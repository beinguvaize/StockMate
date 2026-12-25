-- Undo of 20270296_till_bill_gst_way.sql. Before the undo of 20270295. The way kept on a
-- bill stays there. Once a bill was flagged its row stays too, and so does the word
-- GST_SETTING_CHANGED in the list of kinds; the function goes back all the same.
DO $undo$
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
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_fn) IS DISTINCT FROM 'a3c19f472791e86103be2f0fdf845a78' THEN
    RAISE EXCEPTION 'undo 20270296: till_process_sale is not the body 20270296 left; nothing changed';
  END IF;
  IF EXISTS (SELECT 1 FROM public.till_bill_exceptions WHERE kind = 'GST_SETTING_CHANGED') THEN
    RAISE NOTICE 'undo 20270296: bills are flagged GST_SETTING_CHANGED; the word stays in the list of kinds';
  ELSE
    ALTER TABLE public.till_bill_exceptions DROP CONSTRAINT till_bill_exceptions_kind_check;
    EXECUTE 'ALTER TABLE public.till_bill_exceptions ADD CONSTRAINT till_bill_exceptions_kind_check ' || replace(v_chk, ', ''GST_SETTING_CHANGED''::text', '');
  END IF;
  v_def := pg_get_functiondef(v_fn);
  FOR i IN REVERSE array_length(a, 1) .. 1 LOOP
    v_def := replace(v_def, a[i][2], a[i][1]);
  END LOOP;
  EXECUTE v_def;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_fn) <> 'ccec70cba72f98a9a58e160d3b12b51b' THEN
    RAISE EXCEPTION 'undo 20270296: the body from before did not come back; nothing changed';
  END IF;
END
$undo$;
