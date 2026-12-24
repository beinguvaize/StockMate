/**
 * Editing a saved quotation, proforma, delivery challan or invoice-only bill.
 *
 * Two things the New document page decided are not stored as such, so they
 * are read back from the figures it did store:
 *
 *   - whether the prices have GST in them. The choice can be made for one
 *     document, so the shop's own setting is only the last resort. A line
 *     keeps the taxable value it was saved with, and only one way of reading
 *     the price gives that value.
 *   - the bill's extra charges and discount. The saved total is
 *     goods + charges - discount, so what is left after the goods is both.
 */
import { calculateGST } from './gstEngine';
import { resolvePrice, tierPrice } from './priceResolver';

const num = (v) => Number(v) || 0;
const r2 = (v) => Math.round((num(v) + Number.EPSILON) * 100) / 100;
const near = (a, b) => Math.abs(num(a) - num(b)) < 0.005;
const MODES = ['EXCLUSIVE', 'INCLUSIVE', 'NONE'];

/** The modes that give this line the taxable value and tax it was saved with. */
const lineModes = (line) => {
  if (line?.taxable == null) return [];
  return MODES.filter((taxMode) => {
    const [l] = calculateGST([line], '', '', { taxMode }).items;
    return near(l.taxable, line.taxable) && near(l.totalTax, line.totalTax);
  });
};

/** @returns {{ taxMode, adjust, lineDiscount, discountTotal }} */
export function estimateEditBasis(estimate, shopTaxMode) {
  const shop = String(shopTaxMode || 'EXCLUSIVE').toUpperCase();
  const items = Array.isArray(estimate?.items) ? estimate.items : [];
  // A line at 0%, or one changed since, fits every mode or none: it says
  // nothing. The lines are asked before the document's own sums because the
  // old editor rewrote the sums as "GST on top" and left the lines alone.
  const told = items.map(lineModes).find((m) => m.length === 1);
  const sums = (taxMode) => calculateGST(items, '', '', { taxMode });
  const byTotals = MODES.filter((m) => near(sums(m).taxable, estimate?.taxable_amount) && near(sums(m).totalTax, estimate?.tax_total));
  const taxMode = shop === 'NONE' ? 'NONE' : told?.[0] || (byTotals.length === 1 ? byTotals[0] : shop);
  // The goods are a whole rupee amount; its three stored parts are each rounded.
  const goods = Math.round(num(estimate?.taxable_amount) + num(estimate?.tax_total) + num(estimate?.round_off));
  const lineDiscount = sums(taxMode).discount;
  const discountTotal = num(estimate?.discount_total);
  let adjust = estimate?.grand_total == null ? 0 : r2(num(estimate.grand_total) - goods);
  // A total is never saved below 0, so at 0 it does not say how much bigger than
  // the goods the discount was. discount_total does. (Extra charges on such a
  // document are not stored anywhere and cannot be told apart.)
  if (estimate?.grand_total != null && num(estimate.grand_total) <= 0) {
    adjust = Math.min(adjust, r2(lineDiscount - discountTotal));
  }
  return { taxMode, adjust, lineDiscount, discountTotal };
}

/** The figures of the lines as they are now, on that basis. */
export function estimateEditTotals(lines, basis, businessState, partyState) {
  const gst = calculateGST(lines, businessState, partyState || '', { taxMode: basis.taxMode });
  // Stopped at 0: save only the discount the charges do not cancel, or the
  // charges are gone on the next edit (documentTotals.estimateDiscountTotal).
  const stopped = r2(gst.grandTotal + basis.adjust) <= 0;
  return {
    gst,
    adjust: basis.adjust,
    total: Math.max(0, r2(gst.grandTotal + basis.adjust)),
    discountTotal: stopped
      ? r2(gst.discount + Math.max(0, -basis.adjust))
      : Math.max(0, r2(basis.discountTotal + gst.discount - basis.lineDiscount)),
  };
}

/**
 * A product's price for a tier: the price list, else the product's own
 * wholesale / distributor price, as the New document page prices a line.
 */
export const tierRate = (product, priceLists, tier, qty = 1) =>
  resolvePrice(priceLists, product.id, tier, qty || 1, tierPrice(product, tier));

/**
 * The lines at another tier's prices. A line added in the editor names its
 * product in `id`, one saved from New document in `productId`. A typed line,
 * or a product no longer in the list, keeps its price.
 */
export const repriceLines = (lines, products, priceLists, tier) => lines.map((l) => {
  const pid = l.id || l.productId;
  const p = pid && (products || []).find((x) => x.id === pid);
  return p ? { ...l, rate: tierRate(p, priceLists, tier, l.qty) || l.rate } : l;
});

/** The client picker's "Walk-in" when the estimate has a typed customer. */
export const WALK_IN = 'walk-in';
const NOBODY = { client_id: null, client_name: 'Walk-in', client_gstin: null, client_phone: null, client_address: null, place_of_supply: null };

/**
 * Who the estimate is for, as it is saved. A customer typed by hand on New
 * document has no client_id, and one deleted since is not in the list: both
 * keep the details the estimate already has. They are not "Walk-in".
 *
 * @returns {{ party, keptName, state }} keptName: set when the kept details are used
 */
export function estimateParty(estimate, clientId, clients) {
  if (clientId === WALK_IN) return { party: { ...NOBODY }, keptName: null, state: '' };
  const c = clientId && (clients || []).find((x) => x.id === clientId);
  if (c) {
    // Every detail is the chosen client's. For the client the estimate already
    // has, a detail their record lacks stays as saved. `contact` is the
    // contact person, not a number.
    const same = c.id === estimate?.client_id;
    const own = (value, saved) => value || (same && saved) || null;
    const state = own(c.state, estimate?.place_of_supply);
    return {
      party: {
        client_id: c.id, client_name: c.name || 'Walk-in',
        client_gstin: own(c.gstin || c.gst_no, estimate?.client_gstin),
        client_phone: own(c.phone, estimate?.client_phone),
        client_address: own(c.address, estimate?.client_address),
        place_of_supply: state,
      },
      keptName: null, state: state || '',
    };
  }
  if (estimate && (clientId || null) === (estimate.client_id || null)) {
    return {
      party: {
        client_id: estimate.client_id || null, client_name: estimate.client_name || 'Walk-in', client_gstin: estimate.client_gstin || null,
        client_phone: estimate.client_phone || null, place_of_supply: estimate.place_of_supply || null,
      },
      keptName: estimate.client_name && estimate.client_name !== 'Walk-in' ? estimate.client_name : null,
      state: estimate.place_of_supply || '',
    };
  }
  return { party: { ...NOBODY, client_id: clientId || null }, keptName: null, state: '' };
}

/**
 * The rows between the goods and the total: extra charges and the bill
 * discount, so a printed estimate adds up. They are not stored as such: the
 * total says what they come to together, and discount_total the discount. When
 * a line has a discount too, or the total stopped at 0, the two cannot be told
 * apart for every saved document, so one row holds both.
 *
 * @returns {Array<{ label: string, amount: number }>} amounts signed
 */
export function estimateAdjustRows(estimate) {
  if (estimate?.grand_total == null) return [];
  const goods = Math.round(num(estimate.taxable_amount) + num(estimate.tax_total) + num(estimate.round_off));
  const net = r2(num(estimate.grand_total) - goods);
  if (net === 0 && !num(estimate.discount_total)) return [];
  const items = Array.isArray(estimate.items) ? estimate.items : [];
  const lineDiscounts = items.some((l) => num(l?.discountPercent) || num(l?.discountAbs) || num(l?.discount));
  const discount = num(estimate.discount_total);
  const charges = r2(net + discount);
  const known = !lineDiscounts && num(estimate.grand_total) > 0 && charges >= 0;
  const rows = known
    ? [{ label: 'Extra charges', amount: charges }, { label: 'Discount', amount: -discount }]
    : [{ label: 'Charges less discount', amount: net }];
  return rows.filter((r) => r.amount !== 0);
}
