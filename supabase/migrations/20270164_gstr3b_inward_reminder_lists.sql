-- GSTR-3B section 4: say which bills and suppliers the reminders are about
-- ============================================================================
--
-- Before (production, read 6 Dec 2026): get_gstr3b_inward counts three gaps
-- but does not name them:
--   not_recorded  {bills, lines, value}  lines with no GST saved
--   no_gstin      {bills, lines, tax}    GST saved, supplier has no valid GSTIN
--   no_bill_no    {bills, lines, tax}    credit taken with no supplier bill no.
-- The approved GSTR-3B screen (board wpgst-07) turns them into reminder lines
-- that open the bills, or name the supplier to add a GSTIN for. Without the
-- ids the screen would have to re-derive "no GST recorded" itself: a second
-- copy of the rule.
--
-- After: three keys added, nothing else changes (every existing key, figure
-- and the signature stay as they are; Ask AI reads none of the new keys):
--   not_recorded.bill_keys   the bills (bill_id, else the line id) behind
--                            not_recorded.bills
--   no_bill_no.bill_keys     the same for no_bill_no.bills
--   no_gstin.suppliers       [{id, name, bills, tax}], largest GST first
-- The lines read the supplier's id and name (the supplier's current name,
-- else the name saved on the line).
--
-- Guards: md5 of get_gstr3b_inward as production had it; anchors matched
-- exactly once; grants kept (CREATE OR REPLACE, same signature); self-check.
--
-- Rollback: re-apply get_gstr3b_inward from 20270149.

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

DO $patch$
DECLARE
  v_sig regprocedure := to_regprocedure('public.get_gstr3b_inward(uuid,date,date)');
  v_def text;
BEGIN
  IF v_sig IS NULL OR md5(pg_get_functiondef(v_sig)) <> 'f24dc5627d4f9bfcc9d19f5f70762d4d' THEN
    RAISE EXCEPTION 'get_gstr3b_inward is missing or not the body production had on 6 Dec 2026';
  END IF;
  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'get_gstr3b_inward') <> 1 THEN
    RAISE EXCEPTION 'get_gstr3b_inward has more than one overload';
  END IF;
  v_def := pg_get_functiondef(v_sig);

  v_def := pg_temp.pgst_swap(v_def,
    E'    SELECT p.id, COALESCE(p.bill_id, p.id) AS bill_key, NULLIF(btrim(p.bill_no), '''') IS NULL AS no_bill_no,\n',
    E'    SELECT p.id, COALESCE(p.bill_id, p.id) AS bill_key, NULLIF(btrim(p.bill_no), '''') IS NULL AS no_bill_no,\n'
    '           p.supplier_id, COALESCE(NULLIF(btrim(s.name), ''''), p.supplier_name) AS supplier_name,\n',
    'line columns');
  v_def := pg_temp.pgst_swap(v_def,
    E'                       FROM lp WHERE src = ''NOT_RECORDED''),\n',
    E'                       FROM lp WHERE src = ''NOT_RECORDED'')\n'
    '                    -- 20270164: which bills, for the reminder that opens them.\n'
    '                    || jsonb_build_object(''bill_keys'', (SELECT COALESCE(jsonb_agg(DISTINCT bill_key), ''[]''::jsonb)\n'
    '                                                          FROM lp WHERE src = ''NOT_RECORDED'')),\n',
    'not_recorded');
  v_def := pg_temp.pgst_swap(v_def,
    E'                   FROM lp WHERE src <> ''NOT_RECORDED'' AND NOT valid_gstin),\n',
    E'                   FROM lp WHERE src <> ''NOT_RECORDED'' AND NOT valid_gstin)\n'
    '                -- 20270164: whose GSTIN to add, largest GST first.\n'
    '                || jsonb_build_object(''suppliers'', (SELECT COALESCE(jsonb_agg(jsonb_build_object(\n'
    '                       ''id'', x.supplier_id, ''name'', x.supplier_name, ''bills'', x.bills, ''tax'', x.tax)\n'
    '                       ORDER BY x.tax DESC, x.supplier_name), ''[]''::jsonb)\n'
    '                     FROM (SELECT supplier_id, supplier_name, count(DISTINCT bill_key) AS bills,\n'
    '                                  ROUND(COALESCE(sum(tax), 0), 2) AS tax\n'
    '                             FROM lp WHERE src <> ''NOT_RECORDED'' AND NOT valid_gstin\n'
    '                            GROUP BY supplier_id, supplier_name) x)),\n',
    'no_gstin');
  v_def := pg_temp.pgst_swap(v_def,
    E'                     FROM lp WHERE src <> ''NOT_RECORDED'' AND eligible AND no_bill_no),\n',
    E'                     FROM lp WHERE src <> ''NOT_RECORDED'' AND eligible AND no_bill_no)\n'
    '                  -- 20270164: which bills, for the reminder that opens them.\n'
    '                  || jsonb_build_object(''bill_keys'', (SELECT COALESCE(jsonb_agg(DISTINCT bill_key), ''[]''::jsonb)\n'
    '                                                        FROM lp WHERE src <> ''NOT_RECORDED'' AND eligible AND no_bill_no)),\n',
    'no_bill_no');
  EXECUTE v_def;
END
$patch$;

-- ── what was meant is what landed ───────────────────────────────────────────
DO $post$
DECLARE v_src text;
BEGIN
  SELECT prosrc INTO v_src FROM pg_proc WHERE oid = 'public.get_gstr3b_inward(uuid,date,date)'::regprocedure;
  IF position('''bill_keys''' IN v_src) = 0 OR position('''suppliers''' IN v_src) = 0
     OR position('NOT COALESCE(p_tenant_id = public.current_tenant_id(), false)' IN v_src) = 0 THEN
    RAISE EXCEPTION 'get_gstr3b_inward did not get its lists, or lost its shop check';
  END IF;
  IF NOT (SELECT prosecdef FROM pg_proc WHERE oid = 'public.get_gstr3b_inward(uuid,date,date)'::regprocedure)
     OR (SELECT provolatile FROM pg_proc WHERE oid = 'public.get_gstr3b_inward(uuid,date,date)'::regprocedure) <> 's' THEN
    RAISE EXCEPTION 'get_gstr3b_inward lost SECURITY DEFINER or STABLE';
  END IF;
  IF NOT has_function_privilege('authenticated', 'public.get_gstr3b_inward(uuid,date,date)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.get_gstr3b_inward(uuid,date,date)', 'EXECUTE') THEN
    RAISE EXCEPTION 'get_gstr3b_inward grants changed';
  END IF;
END
$post$;
