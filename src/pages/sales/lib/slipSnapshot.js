/**
 * The slip printed right after a POS sale (CashBillPrint).
 * ==========================================================================
 *
 * It used to get only {name, quantity, price} per line and the total, then
 * guessed the discount as `subtotal - total`. On a GST-exclusive bill the
 * tax is in the total, so the guess came out as no discount and no GST line
 * (Subtotal 100, TOTAL 118, nothing in between), and a discount on such a
 * bill vanished from the slip. Every slip also said "Walk-in".
 *
 * Now the slip is a snapshot of the bill as it was saved: the same payload
 * that went to process_sale (total, discount, paid amount, payment method,
 * lines with their GST rate and packet fields) plus the GST figure the cart
 * showed. Display only. Nothing here works out money on its own: each row
 * is one of those saved figures, rounded to paise the way the server rounds
 * the total.
 */

const r2 = (n) => Math.round((Number(n) || 0) * 100) / 100;
const MODES = ['EXCLUSIVE', 'INCLUSIVE', 'NONE'];

/**
 * The snapshot, built from the payload that was saved.
 *   saleData   the object handed to onPlaceSale (id set)
 *   clientName the named client's name, or null for a walk-in
 *   taxMode    'EXCLUSIVE' | 'INCLUSIVE' | 'NONE'
 */
export function slipSnapshot({ saleData, clientName = null, taxMode = 'EXCLUSIVE', date = new Date().toISOString() }) {
  const s = saleData || {};
  const mode = MODES.includes(String(taxMode).toUpperCase()) ? String(taxMode).toUpperCase() : 'EXCLUSIVE';
  return {
    id: s.id,
    date,
    clientName: s.clientId && s.clientId !== 'WALKIN' ? (clientName || 'Client') : null,
    paymentMethod: s.paymentMethod || 'CASH',
    status: s.status || null,
    taxMode: mode,
    items: (s.items || []).map((i) => ({
      name: i.name,
      quantity: i.quantity,
      price: i.price,
      taxRate: Number(i.taxRate ?? 0),
      ...(i.sellUnitName ? { sellUnitName: i.sellUnitName, sellQty: i.sellQty, sellUnitPrice: i.sellUnitPrice } : {}),
      ...(Array.isArray(i.imeis) && i.imeis.length ? { imeis: i.imeis } : {}),
    })),
    tax: mode === 'NONE' ? 0 : r2(s.tax),
    discount: r2(s.discount),
    // GST worked out after the discount: the slip shows the discount first.
    gstAfterDiscount: s.gstAfterDiscount === true,
    deliveryFee: r2(s.fulfillmentType === 'DELIVERY' ? s.deliveryFee : 0),
    serviceCharge: r2(s.serviceCharge),
    totalAmount: r2(s.totalAmount),
    paidAmount: r2(s.paidAmount),
    amountReceived: s.amountReceived == null ? null : r2(s.amountReceived),
  };
}

/** Line amount as printed: packet lines show the packet count and price. */
export function slipLine(it) {
  const isPkt = !!it.sellUnitName;
  const rate = isPkt ? Number(it.sellUnitPrice || 0) : Number(it.price || it.sellingPrice || 0);
  const qty = isPkt ? Number(it.sellQty || 0) : Number(it.quantity || 0);
  return { isPkt, rate, qty, amount: r2(rate * qty) };
}

/**
 * What the slip shows under the lines, in order. Each row is
 * { key, label, amount, sign } where sign is '+', '-' or '' (informational).
 * A snapshot without the new fields (none today, kept for safety) prints as
 * before: subtotal, the old derived discount, total.
 */
export function slipRows(sale) {
  const items = Array.isArray(sale?.items) ? sale.items : [];
  const subtotal = r2(items.reduce((acc, it) => acc + slipLine(it).amount, 0));
  const total = r2(sale?.totalAmount ?? sale?.total_amount ?? subtotal);
  const rows = [{ key: 'subtotal', label: 'Subtotal', amount: subtotal, sign: '' }];

  const hasSnapshot = sale && Object.prototype.hasOwnProperty.call(sale, 'taxMode');
  if (!hasSnapshot) {
    const discount = r2(Math.max(0, subtotal - total));
    if (discount > 0) rows.push({ key: 'discount', label: 'Discount', amount: discount, sign: '-' });
    rows.push({ key: 'total', label: 'TOTAL', amount: total, sign: '' });
    return rows;
  }

  const tax = Number(sale.tax) || 0;
  const discountFirst = sale.gstAfterDiscount === true && sale.discount > 0;
  if (discountFirst) rows.push({ key: 'discount', label: 'Discount', amount: sale.discount, sign: '-' });
  if (sale.taxMode === 'EXCLUSIVE' && tax > 0) rows.push({ key: 'gst', label: 'GST', amount: tax, sign: '+' });
  if (sale.taxMode === 'INCLUSIVE' && tax > 0) rows.push({ key: 'gst', label: 'Incl. GST', amount: tax, sign: '' });
  if (sale.deliveryFee > 0) rows.push({ key: 'delivery', label: 'Delivery', amount: sale.deliveryFee, sign: '+' });
  if (sale.serviceCharge > 0) rows.push({ key: 'service', label: 'Service charge', amount: sale.serviceCharge, sign: '+' });
  if (sale.discount > 0 && !discountFirst) rows.push({ key: 'discount', label: 'Discount', amount: sale.discount, sign: '-' });
  rows.push({ key: 'total', label: 'TOTAL', amount: total, sign: '' });

  const paid = Number(sale.paidAmount) || 0;
  if (paid < total - 0.004) {
    rows.push({ key: 'paid', label: 'Paid', amount: r2(paid), sign: '' });
    rows.push({ key: 'balance', label: 'Balance due', amount: r2(total - paid), sign: '' });
  }
  return rows;
}

/** Paid in full at the counter (a cash bill) or not (money still owed). */
export function slipFullyPaid(sale) {
  if (!sale || !Object.prototype.hasOwnProperty.call(sale, 'taxMode')) return true;
  return (Number(sale.paidAmount) || 0) >= r2(sale.totalAmount) - 0.004;
}

/** Heading, customer and footer words; true to what the bill is. Never a tax invoice. */
export function slipWords(sale) {
  const paid = slipFullyPaid(sale);
  return {
    title: paid ? 'Cash Bill' : 'Credit Bill',
    customer: sale?.clientName || 'Walk-in',
    footer: paid ? 'This is a cash bill. Not a tax invoice.' : 'Not a tax invoice.',
  };
}
