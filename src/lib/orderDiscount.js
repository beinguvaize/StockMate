/**
 * An order discount on a bill, spread over its lines.
 * ==========================================================================
 *
 * On a shop whose prices are before GST (EXCLUSIVE), a discount given on the
 * bill reduces the taxable value, so GST is worked out on what is left. The
 * discount is shared out in proportion to each line's value (quantity x
 * rate), each share rounded to the paisa; the LAST line takes whatever
 * rounding leaves, so the shares add up to the discount exactly.
 *
 * The server holds the same rule (sale_order_discount_shares, migration
 * 20270170) and it is the server's figure the books and GSTR-3B use. This
 * copy exists so the bill on screen, the slip and the saved total agree with
 * it to the paisa. The phone has the same function (order_discount.dart).
 */

const num = (v) => (Number.isFinite(Number(v)) ? Number(v) : 0);

/**
 * Round half away from zero to the paisa, like Postgres ROUND(numeric, 2).
 * The tiny nudge keeps 12.345 (stored as 12.34499...) rounding up as it does
 * in the database, where the value is exact.
 */
export const roundPaisa = (n) => {
  const v = num(n);
  const s = v < 0 ? -1 : 1;
  return (s * Math.round(Math.abs(v) * 100 + 1e-7)) / 100;
};

/**
 * @param {number[]} lineValues  each line's quantity x rate, in bill order
 * @param {number}   discount    the order discount in rupees
 * @returns {{ discount: number, shares: number[] }}
 *   discount: what is actually given (rounded, never below 0 or above the
 *   lines' total); shares: each line's part, adding up to it exactly.
 */
export function orderDiscountShares(lineValues, discount) {
  const values = (Array.isArray(lineValues) ? lineValues : []).map(num);
  const total = values.reduce((a, b) => a + b, 0);
  const d = Math.min(Math.max(roundPaisa(discount), 0), roundPaisa(total));
  if (!(d > 0) || !(total > 0)) return { discount: 0, shares: values.map(() => 0) };
  const last = values.length - 1;
  const shares = values.map((v, i) => (i === last ? 0 : roundPaisa((d * v) / total)));
  const others = shares.reduce((a, b) => a + b, 0);
  shares[last] = roundPaisa(d - others);
  return { discount: d, shares };
}
