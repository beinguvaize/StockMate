-- GSTR-3B: one net-tax figure, worked out once, on the server
-- ============================================================================
--
-- Before (production, read 7 Dec 2026): three "tax to pay" figures, none of
-- them the server's.
--   * web tile + 6.1: liability less credit per head, each head floored at 0;
--     spare IGST credit never reaches CGST/SGST. 6.1 also shows the whole
--     credit as "paid via ITC" even when it is larger than the tax.
--   * web set-off tab: Sec 49 cross-use, but spare IGST credit goes to CGST
--     first and only then to SGST, so with CGST credit of its own the shop can
--     be shown SGST cash to pay while CGST credit is left unused.
--   * phone: total tax less total credit, floored at 0, which nets CGST
--     credit against SGST tax (not allowed).
--
-- After: two functions. No liability or credit is worked out differently:
-- liability is get_gstr3b_outward's 3.1(a), credit is get_gstr3b_inward's
-- net ITC (4C). Nothing is written anywhere; GL, ledgers, COGS untouched.
--
--   gst_setoff(liability jsonb, credit jsonb) -> jsonb       IMMUTABLE, pure
--     Sec 49(5) with Rule 88A:
--       1. IGST credit against IGST.
--       2. What is left of it against CGST and SGST/UTGST, first to the gap
--          each head's own credit cannot cover, then the rest (CGST, then
--          SGST): IGST credit is used up before any CGST/SGST credit.
--       3. CGST credit against CGST, then IGST. Never SGST.
--       4. SGST/UTGST credit against SGST, then IGST. Never CGST.
--       5. Cess credit against cess only.
--     Returns per head: what was set off and from which credit, cash to pay,
--     credit left (carried forward), and the totals. A negative credit (more
--     reversed than claimed in the period) is owed in its head; a negative
--     liability (returns above sales) owes nothing and is reported.
--
--   get_gstr3b_setoff(p_tenant_id, p_from, p_to) -> jsonb    STABLE, DEFINER
--     The same shop check and period check as get_gstr3b_outward; reads that
--     function's 3.1(a) and get_gstr3b_inward's itc, and returns gst_setoff of
--     them. The web tile, 6.1, the set-off tab and the phone read this.
--
-- Grants: get_gstr3b_setoff signed-in only; gst_setoff internal (no PUBLIC,
-- no anon, no authenticated). One signature each.
--
-- Self-check: the rule's cases below, the flags, the grants.
--
-- Rollback (nothing reads these but the screens that ship with them):
--   DROP FUNCTION public.get_gstr3b_setoff(uuid, date, date);
--   DROP FUNCTION public.gst_setoff(jsonb, jsonb);

DO $pre$
BEGIN
  -- The two figures this reads, as production had them on 7 Dec 2026.
  IF to_regprocedure('public.get_gstr3b_outward(uuid,date,date)') IS NULL
     OR (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('public.get_gstr3b_outward(uuid,date,date)'))
        <> '559eb30414de921b5fab7ba3094866cd' THEN
    RAISE EXCEPTION 'get_gstr3b_outward is missing or not the body this was written against';
  END IF;
  IF to_regprocedure('public.get_gstr3b_inward(uuid,date,date)') IS NULL
     OR (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('public.get_gstr3b_inward(uuid,date,date)'))
        <> 'aa572a64ed699ac3722b525349a2d4c6' THEN
    RAISE EXCEPTION 'get_gstr3b_inward is missing or not the body this was written against';
  END IF;
  -- No other signature to collide with or leave behind.
  IF EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace
              AND proname IN ('gst_setoff', 'get_gstr3b_setoff')
              AND oid NOT IN (COALESCE(to_regprocedure('public.gst_setoff(jsonb,jsonb)'), 0),
                              COALESCE(to_regprocedure('public.get_gstr3b_setoff(uuid,date,date)'), 0))) THEN
    RAISE EXCEPTION 'another gst_setoff / get_gstr3b_setoff signature exists; drop it first';
  END IF;
END
$pre$;

CREATE OR REPLACE FUNCTION public.gst_setoff(p_liability jsonb, p_credit jsonb)
RETURNS jsonb
LANGUAGE plpgsql
IMMUTABLE
SET search_path = public
AS $fn$
DECLARE
  -- liability by head
  li numeric := COALESCE((p_liability ->> 'igst')::numeric, 0);
  lc numeric := COALESCE((p_liability ->> 'cgst')::numeric, 0);
  ls numeric := COALESCE((p_liability ->> 'sgst')::numeric, 0);
  lx numeric := COALESCE((p_liability ->> 'cess')::numeric, 0);
  -- credit by head
  ci numeric := COALESCE((p_credit ->> 'igst')::numeric, 0);
  cc numeric := COALESCE((p_credit ->> 'cgst')::numeric, 0);
  cs numeric := COALESCE((p_credit ->> 'sgst')::numeric, 0);
  cx numeric := COALESCE((p_credit ->> 'cess')::numeric, 0);
  -- reversal above credit, owed in its head; liability below zero, ignored
  ri numeric := GREATEST(-ci, 0);  rc numeric := GREATEST(-cc, 0);
  rs numeric := GREATEST(-cs, 0);  rx numeric := GREATEST(-cx, 0);
  ni numeric;  nc numeric;  ns numeric;  nx numeric;
  -- credit used: <from>_<against>
  u_ii numeric := 0;  u_ic numeric := 0;  u_is numeric := 0;
  u_cc numeric := 0;  u_ci numeric := 0;
  u_ss numeric := 0;  u_si numeric := 0;
  u_xx numeric := 0;
  gap_c numeric;  gap_s numeric;  x numeric;
  liab jsonb;  cred jsonb;
BEGIN
  ni := GREATEST(-li, 0);  nc := GREATEST(-lc, 0);  ns := GREATEST(-ls, 0);  nx := GREATEST(-lx, 0);
  li := GREATEST(li, 0) + ri;  lc := GREATEST(lc, 0) + rc;  ls := GREATEST(ls, 0) + rs;  lx := GREATEST(lx, 0) + rx;
  ci := GREATEST(ci, 0);  cc := GREATEST(cc, 0);  cs := GREATEST(cs, 0);  cx := GREATEST(cx, 0);
  liab := jsonb_build_object('igst', ROUND(li, 2), 'cgst', ROUND(lc, 2), 'sgst', ROUND(ls, 2), 'cess', ROUND(lx, 2));
  cred := jsonb_build_object('igst', ROUND(ci, 2), 'cgst', ROUND(cc, 2), 'sgst', ROUND(cs, 2), 'cess', ROUND(cx, 2));

  -- 1. IGST credit against IGST.
  u_ii := LEAST(ci, li);  ci := ci - u_ii;  li := li - u_ii;
  -- 2. The rest of it against CGST and SGST: first the gap each head's own
  --    credit leaves, then whatever is left (it must be used up first).
  gap_c := GREATEST(lc - cc, 0);
  gap_s := GREATEST(ls - cs, 0);
  u_ic := LEAST(ci, gap_c);  ci := ci - u_ic;
  u_is := LEAST(ci, gap_s);  ci := ci - u_is;
  x := LEAST(ci, lc - u_ic); u_ic := u_ic + x;  ci := ci - x;
  x := LEAST(ci, ls - u_is); u_is := u_is + x;  ci := ci - x;
  lc := lc - u_ic;  ls := ls - u_is;
  -- 3. CGST credit against CGST, then IGST.
  u_cc := LEAST(cc, lc);  cc := cc - u_cc;  lc := lc - u_cc;
  u_ci := LEAST(cc, li);  cc := cc - u_ci;  li := li - u_ci;
  -- 4. SGST/UTGST credit against SGST, then IGST.
  u_ss := LEAST(cs, ls);  cs := cs - u_ss;  ls := ls - u_ss;
  u_si := LEAST(cs, li);  cs := cs - u_si;  li := li - u_si;
  -- 5. Cess against cess.
  u_xx := LEAST(cx, lx);  cx := cx - u_xx;  lx := lx - u_xx;

  RETURN jsonb_build_object(
    'rule', 'sec49_rule88a',
    'liability', liab,
    'credit', cred,
    'used', jsonb_build_object(
      'igst_igst', ROUND(u_ii, 2), 'igst_cgst', ROUND(u_ic, 2), 'igst_sgst', ROUND(u_is, 2),
      'cgst_cgst', ROUND(u_cc, 2), 'cgst_igst', ROUND(u_ci, 2),
      'sgst_sgst', ROUND(u_ss, 2), 'sgst_igst', ROUND(u_si, 2),
      'cess_cess', ROUND(u_xx, 2)),
    -- by the tax it paid (6.1 "paid through ITC")
    'paid_via_itc', jsonb_build_object(
      'igst', ROUND(u_ii + u_ci + u_si, 2), 'cgst', ROUND(u_ic + u_cc, 2),
      'sgst', ROUND(u_is + u_ss, 2), 'cess', ROUND(u_xx, 2)),
    -- by the credit it came out of (the credit ledger's "utilised")
    'itc_used', jsonb_build_object(
      'igst', ROUND(u_ii + u_ic + u_is, 2), 'cgst', ROUND(u_cc + u_ci, 2),
      'sgst', ROUND(u_ss + u_si, 2), 'cess', ROUND(u_xx, 2)),
    'cash', jsonb_build_object('igst', ROUND(li, 2), 'cgst', ROUND(lc, 2), 'sgst', ROUND(ls, 2), 'cess', ROUND(lx, 2)),
    'cash_total', ROUND(li, 2) + ROUND(lc, 2) + ROUND(ls, 2) + ROUND(lx, 2),
    'leftover', jsonb_build_object('igst', ROUND(ci, 2), 'cgst', ROUND(cc, 2), 'sgst', ROUND(cs, 2), 'cess', ROUND(cx, 2)),
    'leftover_total', ROUND(ci, 2) + ROUND(cc, 2) + ROUND(cs, 2) + ROUND(cx, 2),
    -- credit reversed above what was claimed: owed, already inside liability
    'reversal_owed', jsonb_build_object('igst', ROUND(ri, 2), 'cgst', ROUND(rc, 2), 'sgst', ROUND(rs, 2), 'cess', ROUND(rx, 2)),
    -- outward tax below zero (returns above sales): nothing owed, not credit
    'liability_below_zero', jsonb_build_object('igst', ROUND(ni, 2), 'cgst', ROUND(nc, 2), 'sgst', ROUND(ns, 2), 'cess', ROUND(nx, 2)));
END
$fn$;

COMMENT ON FUNCTION public.gst_setoff(jsonb, jsonb) IS
  'GST credit set-off, Sec 49(5) with Rule 88A: per head set-off, cash to pay, credit carried forward. '
  'Pure. The only place the net tax to pay is worked out; read through get_gstr3b_setoff.';

REVOKE ALL ON FUNCTION public.gst_setoff(jsonb, jsonb) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.get_gstr3b_setoff(p_tenant_id uuid, p_from date, p_to date)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $fn$
DECLARE
  v_out jsonb;
  v_in  jsonb;
BEGIN
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;
  IF p_from IS NULL OR p_to IS NULL OR p_from > p_to THEN
    RAISE EXCEPTION 'GSTR3B_PERIOD_INVALID: the period must start on or before its end (got % to %)', p_from, p_to
      USING ERRCODE = 'invalid_parameter_value';
  END IF;
  v_out := public.get_gstr3b_outward(p_tenant_id, p_from, p_to);
  v_in  := public.get_gstr3b_inward(p_tenant_id, p_from, p_to);
  IF v_out #> '{section3_1,a}' IS NULL OR v_in -> 'itc' IS NULL THEN
    RAISE EXCEPTION 'GSTR3B_SETOFF_NO_FIGURES: the outward or input figures came back empty';
  END IF;
  RETURN jsonb_build_object('period_from', p_from, 'period_to', p_to)
         || public.gst_setoff(v_out #> '{section3_1,a}', v_in -> 'itc');
END
$fn$;

COMMENT ON FUNCTION public.get_gstr3b_setoff(uuid, date, date) IS
  'GSTR-3B net tax to pay for a period: gst_setoff of get_gstr3b_outward 3.1(a) and get_gstr3b_inward itc. '
  'Read by web (tile, 6.1, set-off) and phone; do not work the net out anywhere else.';

REVOKE ALL ON FUNCTION public.get_gstr3b_setoff(uuid, date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_gstr3b_setoff(uuid, date, date) TO authenticated;

DO $post$
DECLARE
  r   jsonb;
  f   record;
  v_s oid := to_regprocedure('public.gst_setoff(jsonb,jsonb)');
  v_g oid := to_regprocedure('public.get_gstr3b_setoff(uuid,date,date)');
  -- liability, credit, expected cash, expected leftover
  c record;
BEGIN
  FOR c IN SELECT * FROM (VALUES
    -- spare IGST covers the CGST and SGST gaps, then is used up (CGST first);
    -- what is left is the heads' own credit
    ('igst spare', '{"igst":0,"cgst":100,"sgst":100}'::jsonb, '{"igst":150,"cgst":60,"sgst":60}'::jsonb,
                   '{"igst":0,"cgst":0,"sgst":0,"cess":0}'::jsonb, '{"igst":0,"cgst":60,"sgst":10,"cess":0}'::jsonb),
    -- the greedy order would leave SGST 100 in cash here
    ('igst to sgst gap', '{"igst":0,"cgst":100,"sgst":100}'::jsonb, '{"igst":100,"cgst":100,"sgst":0}'::jsonb,
                   '{"igst":0,"cgst":0,"sgst":0,"cess":0}'::jsonb, '{"igst":0,"cgst":0,"sgst":0,"cess":0}'::jsonb),
    -- CGST credit never pays SGST
    ('no cgst to sgst', '{"igst":0,"cgst":0,"sgst":100}'::jsonb, '{"igst":0,"cgst":100,"sgst":0}'::jsonb,
                   '{"igst":0,"cgst":0,"sgst":100,"cess":0}'::jsonb, '{"igst":0,"cgst":100,"sgst":0,"cess":0}'::jsonb),
    -- CGST and SGST credit pay IGST
    ('cgst sgst to igst', '{"igst":100,"cgst":10,"sgst":10}'::jsonb, '{"igst":0,"cgst":60,"sgst":70}'::jsonb,
                   '{"igst":0,"cgst":0,"sgst":0,"cess":0}'::jsonb, '{"igst":0,"cgst":0,"sgst":10,"cess":0}'::jsonb),
    ('all zero', '{}'::jsonb, '{}'::jsonb,
                   '{"igst":0,"cgst":0,"sgst":0,"cess":0}'::jsonb, '{"igst":0,"cgst":0,"sgst":0,"cess":0}'::jsonb),
    ('credit above all', '{"igst":10,"cgst":10,"sgst":10,"cess":5}'::jsonb, '{"igst":100,"cgst":100,"sgst":100,"cess":100}'::jsonb,
                   '{"igst":0,"cgst":0,"sgst":0,"cess":0}'::jsonb, '{"igst":70,"cgst":100,"sgst":100,"cess":95}'::jsonb),
    -- cess only against cess
    ('cess', '{"igst":0,"cgst":0,"sgst":0,"cess":50}'::jsonb, '{"igst":100,"cgst":100,"sgst":100,"cess":20}'::jsonb,
                   '{"igst":0,"cgst":0,"sgst":0,"cess":30}'::jsonb, '{"igst":100,"cgst":100,"sgst":100,"cess":0}'::jsonb),
    -- a reversal above the credit is owed in its head
    ('negative credit', '{"igst":0,"cgst":50,"sgst":50}'::jsonb, '{"igst":0,"cgst":-20,"sgst":10}'::jsonb,
                   '{"igst":0,"cgst":70,"sgst":40,"cess":0}'::jsonb, '{"igst":0,"cgst":0,"sgst":0,"cess":0}'::jsonb)
  ) v(name, l, cr, cash, left_) LOOP
    r := public.gst_setoff(c.l, c.cr);
    IF r -> 'cash' IS DISTINCT FROM c.cash OR r -> 'leftover' IS DISTINCT FROM c.left_
       OR (r ->> 'cash_total')::numeric IS DISTINCT FROM
          (SELECT sum(value::numeric) FROM jsonb_each_text(c.cash)) THEN
      RAISE EXCEPTION 'gst_setoff case "%": got cash % leftover %', c.name, r -> 'cash', r -> 'leftover';
    END IF;
  END LOOP;

  SELECT * INTO f FROM pg_proc WHERE oid = v_s;
  IF f IS NULL OR f.provolatile <> 'i' OR f.prosecdef OR f.proconfig IS DISTINCT FROM ARRAY['search_path=public'] THEN
    RAISE EXCEPTION 'gst_setoff must be IMMUTABLE, invoker, search_path=public';
  END IF;
  IF has_function_privilege('anon', v_s, 'EXECUTE') OR has_function_privilege('authenticated', v_s, 'EXECUTE')
     OR EXISTS (SELECT 1 FROM aclexplode(f.proacl) a WHERE a.grantee = 0) THEN
    RAISE EXCEPTION 'gst_setoff must be internal';
  END IF;
  SELECT * INTO f FROM pg_proc WHERE oid = v_g;
  IF f IS NULL OR f.provolatile <> 's' OR NOT f.prosecdef OR f.proconfig IS DISTINCT FROM ARRAY['search_path=public'] THEN
    RAISE EXCEPTION 'get_gstr3b_setoff must be SECURITY DEFINER, STABLE, search_path=public';
  END IF;
  IF NOT has_function_privilege('authenticated', v_g, 'EXECUTE') OR has_function_privilege('anon', v_g, 'EXECUTE')
     OR EXISTS (SELECT 1 FROM aclexplode(f.proacl) a WHERE a.grantee = 0 AND a.privilege_type = 'EXECUTE') THEN
    RAISE EXCEPTION 'get_gstr3b_setoff grants are wrong: signed-in only';
  END IF;
  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname IN ('gst_setoff', 'get_gstr3b_setoff')) <> 2 THEN
    RAISE EXCEPTION 'gst_setoff / get_gstr3b_setoff must have exactly one signature each';
  END IF;
END
$post$;
