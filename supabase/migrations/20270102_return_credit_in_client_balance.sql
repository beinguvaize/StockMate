-- A sales return credited to a client stays in the client's balance
-- ============================================================================
--
-- The fault (production catalog, read 30 Nov 2026):
--
--   process_sales_return took the return off clients.outstanding_balance by
--   hand (clamped at 0, so it also wiped an advance), and reverse_sales_return
--   added it back by hand. But _recalc_outstanding_for_client, which every
--   sale, payment and re-allocation runs, re-derives the balance from bills
--   and payments only. So a return's credit vanished at the client's next sale
--   or payment, and a reversal after that added the amount back on top: the
--   client was charged it twice.
--
-- Facts the definition rests on:
--   * sales_returns has no refund column. What the books say a return is
--     comes from gl_post_sales_returns: with a client_id it credits
--     Receivables (1100), i.e. the client's account; with no client it credits
--     Cash (1000), i.e. money handed back. So "credited to the account" =
--     a live sales_returns row with a client_id.
--   * reverse_sales_return hard-deletes the row; deleted_at exists and is
--     honoured.
--
-- One definition of a client's balance, in public._client_balance:
--
--     owed on live bills                (as before: unpaid remainder of every
--                                        live sale in UNPAID/PARTIAL/PENDING/
--                                        CREDIT)
--   - unallocated payments              (as before: payments pool minus what
--                                        the replay put on credit bills)
--   - live return credit                (NEW: sales_returns with this
--                                        client_id, not deleted, whose bill, if
--                                        it names one, is not voided or deleted)
--
-- A return is a client-level credit. It does not change any bill's paid
-- amount: "paidAmount" means money received (the cash book, the GL receipts
-- and the collection reports all read it that way), and a return is not money.
-- So a return bigger than what its bill still owes is never lost: the excess
-- simply leaves the balance below zero (an advance). A return against a bill
-- that is later voided or deleted stops counting, because the void already
-- takes the whole bill off the balance.
--
-- Changes:
--   _client_balance (new)           the definition above, read-only (STABLE).
--   _recalc_outstanding_for_client  stores _client_balance. Same signature.
--   audit_outstanding_drift         compares the stored balance with
--                                   _client_balance, so it flags real drift
--                                   only (it used to compare against bills
--                                   alone, flagging every advance and would
--                                   have flagged every return).
--   sales_returns trigger (new)     re-sums the client on insert, delete, or a
--                                   change of client, amount, bill or
--                                   deleted_at. Stands aside while restoring.
--   process_sales_return            the hand adjustment is removed (asserted
--   reverse_sales_return            string replacement; nothing else in either
--                                   body changes, so stock, batches and COGS
--                                   are untouched).
--   recompute_client_outstanding    unchanged: it already delegates to
--                                   _recalc_outstanding_for_client.
--
-- Applying this rewrites NO balance. Each client's stored balance moves to the
-- new definition at its next event (sale, payment, return, void). See the
-- read-only damage query in the report for which clients that changes.
--
-- Guards (production bodies read 30 Nov 2026; anything else aborts):
--   _recalc_outstanding_for_client  627519c170248d55a68c6454438ccc56
--   audit_outstanding_drift         1ec1d6fef6a5b50b03ef1f5acf0eb43b (prod)
--                                   6bcecbcca48490e1f68c690d7b216235 (dev, a comment)
--   process_sales_return            f449596cfa75cb6f6f362c8c3c50b29d
--   reverse_sales_return            97c8d831e5ae416789a865cd2ee36aeb

DO $guard$
DECLARE
  r record;
BEGIN
  IF to_regprocedure('public._client_balance(uuid,text)') IS NOT NULL THEN
    IF position('return_credit_in_client_balance' IN pg_get_functiondef(to_regprocedure('public._client_balance(uuid,text)'))) = 0 THEN
      RAISE EXCEPTION '_client_balance already exists and is not this migration''s. Aborting.';
    END IF;
  END IF;
  FOR r IN
    SELECT * FROM (VALUES
      ('public._recalc_outstanding_for_client(uuid,text)', ARRAY['627519c170248d55a68c6454438ccc56']),
      ('public.audit_outstanding_drift(numeric)',          ARRAY['1ec1d6fef6a5b50b03ef1f5acf0eb43b','6bcecbcca48490e1f68c690d7b216235']),
      ('public.process_sales_return(text,uuid,text,text,text,text,jsonb,numeric,text,date)', ARRAY['f449596cfa75cb6f6f362c8c3c50b29d']),
      ('public.reverse_sales_return(text,uuid)',           ARRAY['97c8d831e5ae416789a865cd2ee36aeb'])
    ) AS v(sig, md5s)
  LOOP
    IF NOT (md5(pg_get_functiondef(r.sig::regprocedure)) = ANY (r.md5s))
       AND position('return_credit_in_client_balance' IN pg_get_functiondef(r.sig::regprocedure)) = 0 THEN
      RAISE EXCEPTION '% is not the body this migration was written against (md5 %). Aborting.',
        r.sig, md5(pg_get_functiondef(r.sig::regprocedure));
    END IF;
  END LOOP;
END
$guard$;

-- ── the one definition ──────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public._client_balance(p_tenant_id uuid, p_client_id text)
 RETURNS numeric
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- return_credit_in_client_balance (20270102)
DECLARE
  v_owed    numeric;
  v_pool    numeric;
  v_alloc   numeric;
  v_returns numeric;
BEGIN
  IF p_client_id IS NULL OR p_tenant_id IS NULL THEN RETURN NULL; END IF;

  -- Dues: unpaid remainder across ALL active sales.
  SELECT COALESCE(SUM(GREATEST(0,
              COALESCE(s."totalAmount",0) - COALESCE(s."paidAmount",0))), 0)
    INTO v_owed
  FROM public.sales s
  WHERE s.tenant_id = p_tenant_id
    AND s."shopId"  = p_client_id
    AND s.deleted_at IS NULL
    AND s.voided_at  IS NULL
    AND UPPER(COALESCE(s."paymentStatus",'')) IN ('UNPAID','PARTIAL','PENDING','CREDIT');

  -- Advance: payment pool not yet consumed by credit sales.
  SELECT COALESCE(SUM(amount), 0) INTO v_pool
  FROM public.client_payments
  WHERE tenant_id = p_tenant_id AND client_id = p_client_id AND deleted_at IS NULL;

  SELECT COALESCE(SUM(LEAST(COALESCE(s."paidAmount",0), COALESCE(s."totalAmount",0))), 0)
    INTO v_alloc
  FROM public.sales s
  WHERE s.tenant_id = p_tenant_id
    AND s."shopId"  = p_client_id
    AND s."paymentMethod" = 'CREDIT'
    AND s.deleted_at IS NULL
    AND s.voided_at  IS NULL;

  -- Return credit: returns booked to this client's account (the GL credits
  -- Receivables for them), not deleted, whose bill -- if they name one -- is
  -- still live. A voided or deleted bill already left the balance whole.
  SELECT COALESCE(SUM(COALESCE(r.total_amount, 0)), 0)
    INTO v_returns
  FROM public.sales_returns r
  LEFT JOIN public.sales s ON s.id = r.sale_id AND s.tenant_id = r.tenant_id
  WHERE r.tenant_id = p_tenant_id
    AND r.client_id = p_client_id
    AND r.deleted_at IS NULL
    AND (s.id IS NULL OR (s.deleted_at IS NULL AND s.voided_at IS NULL));

  RETURN ROUND(v_owed - GREATEST(0, v_pool - v_alloc) - v_returns, 2);
END;
$function$;

REVOKE ALL ON FUNCTION public._client_balance(uuid,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._client_balance(uuid,text) TO service_role;

-- ── the re-sum stores it ────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public._recalc_outstanding_for_client(p_tenant_id uuid, p_client_id text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
-- return_credit_in_client_balance (20270102)
-- The balance is public._client_balance: bills owed, less payments not yet
-- on a credit bill (an advance shows below zero), less live return credit.
BEGIN
  IF p_client_id IS NULL OR p_tenant_id IS NULL THEN RETURN; END IF;

  UPDATE public.clients
    SET outstanding_balance = public._client_balance(p_tenant_id, p_client_id)
    WHERE id = p_client_id AND tenant_id = p_tenant_id;
END;
$function$;

REVOKE ALL ON FUNCTION public._recalc_outstanding_for_client(uuid,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._recalc_outstanding_for_client(uuid,text) TO service_role;

-- ── the nightly audit compares against the same definition ─────────────────
CREATE OR REPLACE FUNCTION public.audit_outstanding_drift(p_threshold numeric DEFAULT 1.0)
 RETURNS TABLE(tenant_id uuid, client_id text, client_name text, shown numeric, computed numeric, delta numeric)
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
-- return_credit_in_client_balance (20270102)
-- computed = public._client_balance, the one definition the re-sum stores.
DECLARE
  t RECORD;
  c RECORD;
  v_owed numeric;
  v_delta numeric;
BEGIN
  FOR t IN SELECT id FROM public.tenants WHERE status <> 'SUSPENDED' LOOP
    FOR c IN
      SELECT id, name, COALESCE(outstanding_balance, 0) AS bal
      FROM public.clients
      WHERE clients.tenant_id = t.id AND clients.deleted_at IS NULL
    LOOP
      v_owed  := COALESCE(public._client_balance(t.id, c.id), 0);
      v_delta := c.bal - v_owed;

      IF ABS(v_delta) >= p_threshold THEN
        INSERT INTO public.audit_log
          (id, tenant_id, action, entity_type, entity_id, summary, metadata, created_at)
        VALUES (
          gen_random_uuid()::text, t.id,
          'OUTSTANDING_DRIFT', 'client', c.id,
          'Client outstanding drift detected: ' || c.name ||
            ' shown=' || c.bal || ' computed=' || v_owed,
          jsonb_build_object('shown', c.bal, 'computed', v_owed, 'delta', v_delta),
          NOW()
        );

        tenant_id   := t.id;
        client_id   := c.id;
        client_name := c.name;
        shown       := c.bal;
        computed    := v_owed;
        delta       := v_delta;
        RETURN NEXT;
      END IF;
    END LOOP;
  END LOOP;
END;
$function$;

REVOKE ALL ON FUNCTION public.audit_outstanding_drift(numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.audit_outstanding_drift(numeric) TO authenticated, service_role;

-- ── a return re-sums its client ─────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public._trg_sales_returns_recalc_outstanding()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- return_credit_in_client_balance (20270102)
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  IF TG_OP = 'INSERT'
     OR (TG_OP = 'UPDATE' AND (
              OLD.client_id    IS DISTINCT FROM NEW.client_id
           OR OLD.total_amount IS DISTINCT FROM NEW.total_amount
           OR OLD.sale_id      IS DISTINCT FROM NEW.sale_id
           OR (OLD.deleted_at IS NULL) <> (NEW.deleted_at IS NULL))) THEN
    PERFORM public._recalc_outstanding_for_client(NEW.tenant_id, NULLIF(NEW.client_id, ''));
  END IF;

  IF TG_OP = 'DELETE'
     OR (TG_OP = 'UPDATE' AND OLD.client_id IS DISTINCT FROM NEW.client_id) THEN
    PERFORM public._recalc_outstanding_for_client(OLD.tenant_id, NULLIF(OLD.client_id, ''));
  END IF;

  RETURN NULL;
END;
$function$;

REVOKE ALL ON FUNCTION public._trg_sales_returns_recalc_outstanding() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._trg_sales_returns_recalc_outstanding() TO service_role;

DROP TRIGGER IF EXISTS trg_sales_returns_outstanding ON public.sales_returns;
CREATE TRIGGER trg_sales_returns_outstanding
  AFTER INSERT OR DELETE OR UPDATE ON public.sales_returns
  FOR EACH ROW EXECUTE FUNCTION public._trg_sales_returns_recalc_outstanding();

-- ── the return functions stop adjusting the balance by hand ────────────────
-- Asserted string replacement: each anchor must occur exactly once, and only
-- that block changes, so every stock, batch and COGS line is byte-identical.
DO $ret$
DECLARE
  r       record;
  v_def   text;
  v_hits  int;
BEGIN
  FOR r IN
    SELECT * FROM (VALUES
      ('public.process_sales_return(text,uuid,text,text,text,text,jsonb,numeric,text,date)',
       E'  IF p_client_id IS NOT NULL AND p_client_id <> '''' THEN\n'
       || E'    UPDATE public.clients\n'
       || E'    SET outstanding_balance = GREATEST(0, COALESCE(outstanding_balance, 0) - p_total_amount)\n'
       || E'    WHERE id = p_client_id\n'
       || E'      AND tenant_id = p_tenant_id;\n'
       || E'  END IF;\n'),
      ('public.reverse_sales_return(text,uuid)',
       E'  IF v_ret.client_id IS NOT NULL AND v_ret.client_id <> '''' THEN\n'
       || E'    UPDATE public.clients\n'
       || E'      SET outstanding_balance = COALESCE(outstanding_balance,0) + COALESCE(v_ret.total_amount,0)\n'
       || E'      WHERE id = v_ret.client_id AND tenant_id = p_tenant_id;\n'
       || E'  END IF;\n')
    ) AS v(sig, anchor)
  LOOP
    v_def := pg_get_functiondef(r.sig::regprocedure);
    IF position('return_credit_in_client_balance' IN v_def) > 0 THEN
      RAISE NOTICE '% already carries this change; left as it is.', r.sig;
    ELSE
      v_hits := (length(v_def) - length(replace(v_def, r.anchor, ''))) / length(r.anchor);
      IF v_hits <> 1 THEN
        RAISE EXCEPTION '%: anchor found % times (expected exactly 1). Aborting.', r.sig, v_hits;
      END IF;
      EXECUTE replace(v_def, r.anchor,
           E'  -- return_credit_in_client_balance (20270102): the client''s balance is\n'
        || E'  -- re-summed from bills, payments and live return credit by the\n'
        || E'  -- sales_returns trigger; it is no longer adjusted by hand here.\n');
    END IF;
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon', r.sig);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated, service_role', r.sig);
  END LOOP;
END
$ret$;
