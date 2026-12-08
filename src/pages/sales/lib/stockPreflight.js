import { exceedsStock } from '../../../lib/units';

const show = (n) => String(Number(Number(n).toFixed(3)));

/**
 * The Complete button's last stock check: one line per cart line that needs
 * more than is available. Uses exceedsStock, the same rule as the cart's own
 * quantity edits, so a weighed 0.3 against a float-summed 0.29999999999999993
 * is not refused at Complete after the cart accepted it.
 *
 * `available(productId)` is the POS's figure: it sums every location (the
 * server's NEGATIVE_STOCK_BLOCKED check uses the selling location only).
 */
export function stockShortfalls(cart, available) {
  return (cart || [])
    .map((item) => {
      const have = available(item.productId);
      return exceedsStock(item.quantity, have)
        ? `${item.name}: need ${show(item.quantity)}, only ${show(have)} in stock`
        : null;
    })
    .filter(Boolean);
}
