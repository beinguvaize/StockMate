-- A supplier payment goes on that supplier's own bill
-- ==================================================
-- Two suppliers can have the same name. Two functions did not keep them apart.
--
-- 1. settle_purchase_payment (Pay on one purchase bill) never looked at whose
--    bill it was. A payment sent with one supplier and another supplier's bill
--    raised the bill's paid amount and lowered the wrong supplier's balance.
--    After: refused, SQLSTATE 22023, nothing written.
--      HINT BILL_OTHER_SUPPLIER    the bill is from another supplier
--      HINT BILL_SUPPLIER_UNKNOWN  the bill has no supplier id, and no live
--                                  supplier or more than one has its name
--    Decided on the purchase row already locked FOR UPDATE.
-- 2. get_supplier_owed ("You owe" on the Dashboard) also counted a row under
--    every supplier with the same name, so such a bill was owed twice.
--    After: a row with a supplier id belongs to that supplier only; an older row
--    with no id goes by its name, when exactly one live supplier has that name.
--    The same rule as the web's src/lib/supplierMatch.js.
--
-- Only the two bodies change: same signatures, owner, grants, volatility
-- (VOLATILE and STABLE), SECURITY DEFINER and search_path, checked below. The
-- restore guard (app.restoring) is in the triggers and is not touched. No row is
-- written or repaired.
--
-- Stands on 20270103 + 20270141 (the bodies' md5 are checked first).
-- Test: supabase/tests/supplier_payment_own_bill_local.sh (local Postgres 17)
-- Undo: supabase/tests/supplier_payment_own_bill_undo.sql

DO $m$
DECLARE
  f record;  r record;  a record;  v_new text;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  FOR f IN SELECT * FROM (VALUES
    ('get_supplier_owed',
     'get_supplier_owed(uuid)',
     '6100057e4c930381004900baaffb8c1c', '5b5546ae8a3b98bfa7d9926d552489f7'),
    ('settle_purchase_payment',
     'settle_purchase_payment(text,uuid,text,text,numeric,text,date,text,text)',
     'bc054ec9f6a3f0c75a033aab2bf3e4f5', '437b383436cfd66150225968a3250713')
  ) v(fn, sig, before_md5, after_md5) LOOP
    IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = f.fn) <> 1
       OR to_regprocedure('public.' || f.sig) IS NULL THEN
      RAISE EXCEPTION '20270258: % must have exactly one version, the known one; not changed', f.fn;
    END IF;
    SELECT oid, prosrc, provolatile, prosecdef, proconfig, proacl::text AS acl, proowner INTO r
      FROM pg_proc WHERE oid = to_regprocedure('public.' || f.sig);
    IF md5(r.prosrc) = f.after_md5 THEN
      RAISE NOTICE '20270258: % already done', f.fn;
      CONTINUE;
    END IF;
    IF md5(r.prosrc) <> f.before_md5 THEN
      RAISE EXCEPTION '20270258: % is not the version expected (md5 %); not changed', f.fn, md5(r.prosrc);
    END IF;

    v_new := r.prosrc;
    IF f.fn = 'get_supplier_owed' THEN
      v_new := replace(v_new, $t$-- dashboard_balance_reads (20270103)
$t$, $t$-- supplier_payment_own_bill (20270258)
-- dashboard_balance_reads (20270103)
$t$);
      v_new := replace(v_new, $t$    SELECT s.id, s.name
      FROM public.suppliers s
$t$, $t$    -- A row with a supplier id is that supplier's only. An older row with no id
    -- goes by its name, but only when one live supplier has that name (alone).
    SELECT s.id, s.name, s.name <> '' AND count(*) OVER (PARTITION BY s.name) = 1 AS alone
      FROM public.suppliers s
$t$);
      v_new := replace(v_new, $t$JOIN pur ON pur.supplier_id = s.id OR pur.supplier_name IS NOT DISTINCT FROM s.name
$t$, $t$JOIN pur ON (pur.supplier_id = s.id OR (COALESCE(pur.supplier_id, '') = '' AND s.alone AND pur.supplier_name = s.name))
$t$);
      v_new := replace(v_new, $t$(sp.supplier_id = s.id OR sp.supplier_name IS NOT DISTINCT FROM s.name)$t$, $t$(sp.supplier_id = s.id OR (COALESCE(sp.supplier_id, '') = '' AND s.alone AND sp.supplier_name = s.name))$t$);
      v_new := replace(v_new, $t$(r.supplier_id = s.id OR r.supplier_name IS NOT DISTINCT FROM s.name)$t$, $t$(r.supplier_id = s.id OR (COALESCE(r.supplier_id, '') = '' AND s.alone AND r.supplier_name = s.name))$t$);
    ELSIF f.fn = 'settle_purchase_payment' THEN
      v_new := replace(v_new, $t$
declare
  v_name text;
$t$, $t$
-- supplier_payment_own_bill (20270258)
declare
  v_name text;
  v_owner text;       -- the supplier id saved on the bill
  v_owner_name text;
$t$);
      v_new := replace(v_new, $t$    select total_amount, coalesce(paid_amount,0) into v_total, v_paid
$t$, $t$    select total_amount, coalesce(paid_amount,0), nullif(supplier_id, ''), nullif(supplier_name, '')
      into v_total, v_paid, v_owner, v_owner_name
$t$);
      v_new := replace(v_new, $t$    -- Read under the lock, so a second device cannot have slipped a payment in
$t$, $t$    -- A bill takes money only from its own supplier. Decided on the row locked
    -- above, so a change of supplier that was under way has finished and is seen.
    -- An older bill with no supplier id goes by its name, when exactly one live
    -- supplier has that name. A resend of a payment already saved is left to the
    -- insert below, which answers it as before.
    if v_owner is null then
      select min(s.id) into v_owner from public.suppliers s
       where s.tenant_id = p_tenant_id and s.deleted_at is null and s.name = v_owner_name
      having count(*) = 1;
    end if;
    if v_owner is distinct from p_supplier_id
       and not exists (select 1 from public.supplier_payments where id = p_id) then
      if v_owner is null then
        raise exception using errcode = '22023', hint = 'BILL_SUPPLIER_UNKNOWN',
          message = 'This bill does not say which supplier it is from, so the payment was not recorded. Edit the bill, choose its supplier, then pay it.';
      end if;
      raise exception using errcode = '22023', hint = 'BILL_OTHER_SUPPLIER',
        message = 'This bill is from another supplier, so the payment was not recorded. Open the supplier the bill is from and pay it there.';
    end if;

    -- Read under the lock, so a second device cannot have slipped a payment in
$t$);
    END IF;
    IF md5(v_new) <> f.after_md5 THEN
      RAISE EXCEPTION '20270258: the new body of % is not the one tested (md5 %); not changed', f.fn, md5(v_new);
    END IF;
    EXECUTE replace(pg_get_functiondef(r.oid), r.prosrc, v_new);

    SELECT oid, prosrc, provolatile, prosecdef, proconfig, proacl::text AS acl, proowner INTO a
      FROM pg_proc WHERE oid = to_regprocedure('public.' || f.sig);
    IF md5(a.prosrc) <> f.after_md5
       OR (a.oid, a.provolatile, a.prosecdef, a.proconfig, a.acl, a.proowner)
          IS DISTINCT FROM (r.oid, r.provolatile, r.prosecdef, r.proconfig, r.acl, r.proowner) THEN
      RAISE EXCEPTION '20270258: the body, settings or grants of % are not as expected; not changed', f.fn;
    END IF;
  END LOOP;
END
$m$;
