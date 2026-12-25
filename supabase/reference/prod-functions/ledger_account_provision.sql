CREATE OR REPLACE FUNCTION public.ledger_account_provision(p_tenant_id uuid, p_want text, p_caller text)
 RETURNS accounts
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
-- For a shop where no live account of the wanted type and no non-LOAN account
-- exists: create the default account of that type and return it. Taken from
-- post_sale_to_ledger (captured md5 ac0680581abb8c946171ea48e5daff62) so the
-- sale, collection, receipt and payment postings provision the same way, with
-- one change: it never hands back a DELETED account.
--
-- The sale trigger looked the generated id up without a deleted_at filter, so
-- a shop that had deleted its auto-created account (and has no other live
-- one) had every new sale posted to the deleted account: the money is in
-- account_transactions but in no live balance. Undeleting it would undo the
-- owner's delete and bring its old entries back into the balances, so a new
-- live account is made instead under the next free id (base, base-2, ...),
-- still derived from the shop and type, so two tills provisioning at once get
-- the same row. Every other shop is unaffected: a live account is still found
-- by the lookups before this is called, and the base id is used as before.
DECLARE
  v_acc    public.accounts;
  v_first  boolean;
  v_base   text;
  v_new_id text;
  n        int := 1;
BEGIN
  SELECT NOT EXISTS (SELECT 1 FROM accounts
                      WHERE tenant_id = p_tenant_id AND deleted_at IS NULL)
    INTO v_first;
  v_base := 'ACC-' || UPPER(substr(md5(p_tenant_id::text || p_want), 1, 10));
  LOOP
    v_new_id := CASE WHEN n = 1 THEN v_base ELSE v_base || '-' || n END;
    INSERT INTO accounts (id, tenant_id, name, type, opening_balance, is_default, created_at)
    VALUES (v_new_id, p_tenant_id,
            CASE p_want WHEN 'CASH' THEN 'Cash' WHEN 'UPI' THEN 'UPI' ELSE 'Bank' END,
            p_want, 0, COALESCE(v_first, false), NOW())
    ON CONFLICT (id) DO NOTHING;
    SELECT * INTO v_acc FROM accounts
     WHERE id = v_new_id AND tenant_id = p_tenant_id AND deleted_at IS NULL;
    EXIT WHEN v_acc.id IS NOT NULL;
    n := n + 1;
    IF n > 20 THEN
      RAISE EXCEPTION '%: no account for tenant % and could not create one (%)',
        p_caller, p_tenant_id, p_want;
    END IF;
  END LOOP;
  RETURN v_acc;
END
$function$
