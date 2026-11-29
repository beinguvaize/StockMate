/**
 * Edit a supplier payment without losing its reference and note.
 *
 * edit_supplier_payment reverses the payment and pays it again under a new id.
 * It carries the method and date over when they are passed as null, but NOT
 * the reference number or the note: it hands p_reference_no / p_note straight
 * to settle_supplier_payment. The edit dialogs change the amount only, so they
 * sent null for both and every edit wiped them.
 *
 * So: a field the caller did not pass is read from the payment as it stands
 * and sent back unchanged. A field the caller did pass (even null, to clear
 * it) is sent as given. If the payment cannot be read, the edit is refused
 * rather than saved with the reference and note blanked.
 *
 * @param client     supabase client (from + rpc)
 * @param opts       { amount, method?, date?, reference_no?, note? }
 * @returns { success: true, newId } | { success: false, error }
 */
export async function editSupplierPaymentKeepingDetails(client, tenantId, paymentId, opts = {}) {
  const { amount, method, date } = opts;
  const has = (k) => Object.prototype.hasOwnProperty.call(opts, k) && opts[k] !== undefined;
  let referenceNo = has('reference_no') ? opts.reference_no : null;
  let note = has('note') ? opts.note : null;

  if (!has('reference_no') || !has('note')) {
    const { data: row, error: readErr } = await client.from('supplier_payments')
      .select('id, reference_no, note')
      .eq('tenant_id', tenantId).eq('id', paymentId).is('deleted_at', null)
      .maybeSingle();
    if (readErr) {
      console.error('editSupplierPayment: could not read the payment before editing it:', readErr);
      return { success: false, error: readErr };
    }
    if (!row) {
      const error = new Error(`Payment ${paymentId} not found, or already deleted`);
      console.error('editSupplierPayment:', error);
      return { success: false, error };
    }
    if (!has('reference_no')) referenceNo = row.reference_no ?? null;
    if (!has('note')) note = row.note ?? null;
  }

  const { data, error } = await client.rpc('edit_supplier_payment', {
    p_tenant_id: tenantId,
    p_payment_id: paymentId,
    p_amount: Number(amount),
    p_method: method ?? null,
    p_date: date ?? null,
    p_reference_no: referenceNo,
    p_note: note,
  });
  if (error) {
    console.error('editSupplierPayment error:', error);
    return { success: false, error };
  }
  return { success: true, newId: data };
}
