-- Generator, run READ-ONLY on PRODUCTION (catalog only). Emits, for each named
-- function, production's exact CREATE OR REPLACE text followed by its exact
-- grants. Apply the output to DEV as one named migration (dev_catchup_<nn>_...).
-- This is how dev_catchup_04, 07 and the dev copy of 20270117 were produced.
-- Replace NAMES with a comma-separated list of function names. Only use it for
-- a name with ONE signature on both projects (a changed signature is a new
-- overload: drop dev's old one first, with the Director's yes).
select string_agg(
  pg_get_functiondef(p.oid) || E';\n' ||
  case when p.proacl is null then '' else
    format(E'REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated, service_role;\n', p.oid::regprocedure) ||
    coalesce((select string_agg(format(E'GRANT EXECUTE ON FUNCTION %s TO %s;\n', p.oid::regprocedure,
                 case when a.grantee = 0 then 'PUBLIC' else quote_ident(pg_get_userbyid(a.grantee)) end), '')
              from aclexplode(p.proacl) a where a.grantee <> p.proowner), '')
  end, E'\n' order by p.proname)
from pg_proc p
where p.pronamespace = 'public'::regnamespace and p.proname = any(string_to_array('NAMES', ','));

-- Still to copy this way (production body is newer, dev's is older, no open PR owns it), 6 Dec 2026:
-- ai_cash_bank, ai_cash_today, ai_expense_summary, ai_gst_by_rate, ai_gst_input, ai_staff_pay,
-- bulk_add_products, complete_appointment, consume_fifo, convert_sale_to_invoice, gl_post_purchases,
-- offset_supplier_credit_note, post_client_payment_to_ledger, process_purchase_return,
-- purchase_line_tax_verdict, record_van_damage, recost_purchase_batches, settle_supplier_payment,
-- submit_van_eod, sync_sales_return_items_from_blob, transfer_inventory_atomic, write_off_batch,
-- write_sale_lines
