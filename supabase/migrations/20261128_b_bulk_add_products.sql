-- bulk_add_products: Bulk add saves products the way a single product is saved
-- ============================================================================
--
-- The Bulk add grid inserted products straight from the browser with
-- products.stock set to the opening quantity and no inventory_balances row.
-- products.stock is a mirror of the balances (trg_sync_product_stock), so the
-- first movement on such a product re-derived it from nothing and the opening
-- stock vanished. And after a partial save the Add button sent every row again
-- under new ids, so the rows that had saved were inserted twice.
--
-- This function is the server half of the fix:
--
--   * One transaction, tenant-checked (same guard as settle_client_payment).
--   * Each product is created as the importer creates one: the products row
--     (stock left to the database), then adjust_inventory_atomic for the
--     opening quantity with the row's cost price. That writes the
--     inventory_balances row, the movement_log entry, and an ADJUSTMENT cost
--     batch, and adjust_inventory_atomic calls recompute_product_cost, the one
--     owner of costPrice. trg_sync_product_stock then sets products.stock.
--     A row with no opening stock still gets its balance row (quantity 0), so
--     no product leaves here without one.
--   * Row ids come from the client and stay the same for a grid row, so a
--     retry finds its own rows and does not insert them again.
--   * A processed_ops claim on (tenant, request id) makes a replay of the same
--     request a read: it reports what is already saved and writes nothing.
--   * ALL OR NOTHING. Every row is checked first. If any row is refused,
--     nothing is written and nothing is claimed, so the corrected grid can be
--     sent again with the same request id. Single create does not force
--     otherwise: it is two separate calls today, so there is no partial
--     semantic to preserve.
--
-- Refusals, each with a reason the shop can act on: missing name, selling or
-- cost price not above 0, a figure that is not a number, negative opening
-- stock, GST outside 0-100, a name or barcode already used by a live product
-- in the shop or by another row of the same grid, an id belonging to another
-- shop. Name duplicates are refused here although single create allows them:
-- a re-pasted sheet is the double insert this fixes.
--
-- Untouched: process_sale, profit and COGS logic, recompute_product_cost.
-- No trigger is added, so the app.restoring guard is not in play.

CREATE OR REPLACE FUNCTION public.bulk_add_products(
  p_tenant_id  uuid,
  p_request_id text,
  p_rows       jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  c_num     constant text := '^\s*-?[0-9]+(\.[0-9]+)?([eE][-+]?[0-9]+)?\s*$';
  v_user    text := (auth.uid())::text;
  v_row     jsonb;
  v_out     jsonb := '[]'::jsonb;
  v_id      text;
  v_name    text;
  v_barcode text;
  v_reason  text;
  v_sell    numeric;
  v_cost    numeric;
  v_stock   numeric;
  v_tax     numeric;
  v_owner   uuid;
  v_refused int := 0;
  v_saved   int := 0;
  v_names   text[] := '{}';
  v_codes   text[] := '{}';
  v_ids     text[] := '{}';
  v_status  text;
BEGIN
  -- IS DISTINCT FROM, not <>: a caller with no users row has a NULL tenant,
  -- and NULL <> x lets them through.
  IF p_tenant_id IS NULL OR (p_tenant_id IS DISTINCT FROM public.current_tenant_id() AND NOT public.is_global_admin()) THEN
    RAISE EXCEPTION 'Access denied';
  END IF;
  IF p_request_id IS NULL OR length(trim(p_request_id)) = 0 OR length(p_request_id) > 100 THEN
    RAISE EXCEPTION 'A request id is required' USING ERRCODE = '22023';
  END IF;
  IF p_rows IS NULL OR jsonb_typeof(p_rows) <> 'array' OR jsonb_array_length(p_rows) = 0 THEN
    RAISE EXCEPTION 'No rows to add' USING ERRCODE = '22023';
  END IF;
  IF jsonb_array_length(p_rows) > 500 THEN
    RAISE EXCEPTION 'At most 500 rows at a time (got %)', jsonb_array_length(p_rows) USING ERRCODE = '22023';
  END IF;

  -- Two grids of the same shop saving at once must not both pass the name and
  -- barcode checks for the same value.
  PERFORM pg_advisory_xact_lock(hashtext('bulk_add_products:' || p_tenant_id::text));

  -- A replay of a request that already ran: report, write nothing.
  IF EXISTS (SELECT 1 FROM public.processed_ops
              WHERE fn = 'bulk_add_products' AND op_id = p_tenant_id::text || ':' || p_request_id) THEN
    SELECT coalesce(jsonb_agg(jsonb_build_object(
             'id', r->>'id',
             'status', CASE WHEN p.id IS NOT NULL THEN 'saved' ELSE 'held' END,
             'reason', CASE WHEN p.id IS NULL THEN 'Not in this request when it was saved. Send it again.' END)
             ORDER BY ord), '[]'::jsonb)
      INTO v_out
      FROM jsonb_array_elements(p_rows) WITH ORDINALITY AS t(r, ord)
      LEFT JOIN public.products p ON p.id = r->>'id' AND p.tenant_id = p_tenant_id;
    RETURN jsonb_build_object('ok', true, 'duplicate', true,
      'saved', (SELECT count(*) FROM jsonb_array_elements(v_out) e WHERE e->>'status' = 'saved'),
      'refused', 0, 'rows', v_out);
  END IF;

  -- Pass 1: check every row, write nothing.
  FOR v_row IN SELECT r FROM jsonb_array_elements(p_rows) AS t(r) LOOP
    v_reason  := NULL;
    v_status  := 'ok';
    v_id      := nullif(trim(coalesce(v_row->>'id', '')), '');
    v_name    := nullif(trim(coalesce(v_row->>'name', '')), '');
    v_barcode := nullif(trim(coalesce(v_row->>'barcode', '')), '');

    IF v_id IS NULL OR length(v_id) > 100 THEN
      v_reason := 'Row has no id. Reload the page and try again.';
    ELSIF v_id = ANY (v_ids) THEN
      v_reason := 'The same row was sent twice.';
    ELSE
      SELECT tenant_id INTO v_owner FROM public.products WHERE id = v_id;
      IF FOUND AND v_owner = p_tenant_id THEN
        v_status := 'saved';              -- an earlier try already wrote it
      ELSIF FOUND THEN
        v_reason := 'This row id is already used. Reload the page and try again.';
      END IF;
    END IF;
    v_ids := v_ids || coalesce(v_id, '');

    IF v_reason IS NULL AND v_status = 'ok' THEN
      IF v_name IS NULL THEN
        v_reason := 'Product name is required.';
      ELSIF coalesce(v_row->>'sellingPrice', '') !~ c_num THEN
        v_reason := 'Selling price must be a number.';
      ELSIF coalesce(v_row->>'costPrice', '') !~ c_num THEN
        v_reason := 'Cost price must be a number.';
      ELSIF coalesce(nullif(v_row->>'stock', ''), '0') !~ c_num THEN
        v_reason := 'Opening stock must be a number.';
      ELSIF coalesce(nullif(v_row->>'taxRate', ''), '0') !~ c_num THEN
        v_reason := 'GST % must be a number.';
      ELSE
        v_sell  := (v_row->>'sellingPrice')::numeric;
        v_cost  := (v_row->>'costPrice')::numeric;
        v_stock := coalesce(nullif(v_row->>'stock', ''), '0')::numeric;
        v_tax   := coalesce(nullif(v_row->>'taxRate', ''), '0')::numeric;
        IF v_sell <= 0 THEN
          v_reason := 'Selling price must be more than 0.';
        ELSIF v_cost <= 0 THEN
          v_reason := 'Cost price must be more than 0.';
        ELSIF v_stock < 0 THEN
          v_reason := 'Opening stock cannot be below 0.';
        ELSIF v_tax < 0 OR v_tax > 100 THEN
          v_reason := 'GST % must be between 0 and 100.';
        ELSIF lower(v_name) = ANY (v_names) THEN
          v_reason := format('"%s" is in this grid twice.', v_name);
        ELSIF EXISTS (SELECT 1 FROM public.products
                       WHERE tenant_id = p_tenant_id AND deleted_at IS NULL
                         AND lower(trim(name)) = lower(v_name)) THEN
          v_reason := format('A product called "%s" is already in the shop.', v_name);
        ELSIF v_barcode IS NOT NULL AND v_barcode = ANY (v_codes) THEN
          v_reason := format('Barcode %s is in this grid twice.', v_barcode);
        ELSIF v_barcode IS NOT NULL AND EXISTS (
                SELECT 1 FROM public.products
                 WHERE tenant_id = p_tenant_id AND deleted_at IS NULL AND barcode = v_barcode) THEN
          v_reason := format('Barcode %s is already on another product.', v_barcode);
        END IF;
      END IF;
      IF v_reason IS NULL THEN
        v_names := v_names || lower(v_name);
        IF v_barcode IS NOT NULL THEN v_codes := v_codes || v_barcode; END IF;
      END IF;
    END IF;

    IF v_reason IS NOT NULL THEN
      v_status := 'refused';
      v_refused := v_refused + 1;
    END IF;
    v_out := v_out || jsonb_build_object('id', v_id, 'status', v_status, 'reason', v_reason);
  END LOOP;

  IF v_refused > 0 THEN
    -- Nothing written, nothing claimed. Rows that would have saved say so.
    SELECT jsonb_agg(CASE WHEN e->>'status' = 'ok'
                          THEN e || jsonb_build_object('status', 'held',
                                    'reason', 'Not saved yet: fix or clear the refused rows, then add again.')
                          ELSE e END ORDER BY ord)
      INTO v_out FROM jsonb_array_elements(v_out) WITH ORDINALITY AS t(e, ord);
    RETURN jsonb_build_object('ok', false, 'duplicate', false, 'saved', 0,
                              'refused', v_refused, 'rows', v_out);
  END IF;

  INSERT INTO public.processed_ops (fn, op_id, tenant_id)
  VALUES ('bulk_add_products', p_tenant_id::text || ':' || p_request_id, p_tenant_id);

  -- Pass 2: write. Only rows that passed and are not already saved.
  FOR v_row IN
    SELECT r FROM jsonb_array_elements(p_rows) WITH ORDINALITY AS t(r, ord)
     WHERE NOT EXISTS (SELECT 1 FROM public.products p
                        WHERE p.id = trim(r->>'id') AND p.tenant_id = p_tenant_id)
     ORDER BY ord
  LOOP
    v_id    := trim(v_row->>'id');
    v_cost  := (v_row->>'costPrice')::numeric;
    v_stock := coalesce(nullif(v_row->>'stock', ''), '0')::numeric;

    INSERT INTO public.products
      (id, tenant_id, name, category, "sellingPrice", "costPrice", "taxRate",
       unit, hsn_code, barcode)
    VALUES
      (v_id, p_tenant_id, trim(v_row->>'name'),
       coalesce(nullif(trim(v_row->>'category'), ''), 'Other'),
       (v_row->>'sellingPrice')::numeric, v_cost,
       coalesce(nullif(v_row->>'taxRate', ''), '0')::numeric,
       coalesce(nullif(trim(v_row->>'unit'), ''), 'pcs'),
       nullif(trim(coalesce(v_row->>'hsn_code', '')), ''),
       nullif(trim(coalesce(v_row->>'barcode', '')), ''));

    -- The importer's call, unchanged: balance + movement + cost batch, and
    -- recompute_product_cost for costPrice. Quantity 0 still writes the
    -- balance row.
    PERFORM public.adjust_inventory_atomic(
      v_id, NULL, v_stock, 'Opening stock (bulk add)', coalesce(v_user, 'system'),
      p_tenant_id, NULL, p_request_id, 'BULK_ADD', true, v_cost);
    v_saved := v_saved + 1;
  END LOOP;

  SELECT jsonb_agg(e || jsonb_build_object('status', 'saved') ORDER BY ord)
    INTO v_out FROM jsonb_array_elements(v_out) WITH ORDINALITY AS t(e, ord);
  RETURN jsonb_build_object('ok', true, 'duplicate', false,
                            'saved', jsonb_array_length(v_out), 'written', v_saved,
                            'refused', 0, 'rows', v_out);
END;
$function$;

COMMENT ON FUNCTION public.bulk_add_products(uuid, text, jsonb) IS
  'Bulk add grid: creates products with opening stock through adjust_inventory_atomic '
  '(balance row, cost batch, recompute_product_cost). All or nothing, client row ids, '
  'processed_ops claim on tenant + request id. Returns per-row saved / refused / held.';

REVOKE ALL ON FUNCTION public.bulk_add_products(uuid, text, jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.bulk_add_products(uuid, text, jsonb) FROM anon;
GRANT EXECUTE ON FUNCTION public.bulk_add_products(uuid, text, jsonb) TO authenticated;
