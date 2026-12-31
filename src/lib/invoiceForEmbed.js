/**
 * The invoice row /embed/invoice/:invoiceId shows, or null when there is none.
 *
 * "Make GST invoice" puts a GST invoice in place of a bill's automatic one
 * ('INV-' || bill) and deletes the automatic one (migration 20270249). A link
 * or a phone that still holds the old id then gets the GST invoice, which the
 * bill points at. A deleted invoice is never returned: a cancelled document
 * must not print.
 */
export async function invoiceForEmbed(supabase, invoiceId) {
  const one = async (query) => {
    const { data, error } = await query.is('deleted_at', null).maybeSingle();
    if (error) throw error;
    return data;
  };
  const own = await one(supabase.from('invoices').select('*').eq('id', invoiceId));
  if (own || !String(invoiceId).startsWith('INV-')) return own;

  const billId = String(invoiceId).slice('INV-'.length);
  const bill = await one(supabase.from('sales').select('id, invoice_id').eq('id', billId));
  if (!bill?.invoice_id) return null;
  return one(supabase.from('invoices').select('*').eq('id', bill.invoice_id).eq('sale_id', bill.id));
}
