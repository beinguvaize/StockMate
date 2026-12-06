/**
 * The cost of one bill after its sales returns, for the Bill-wise profit
 * report. The same rule as the P&L (get_pl_ranged): the bill's stored cost
 * less the cost each return carries on its lines.
 *
 *   cost = sales.totalCogs - sum over the sale's live returns of
 *          sum(quantity x cost_price) of the return's live lines
 *
 * Two kinds of return row exist, told apart by cost_reversed:
 *   - cost_reversed = 0 (every return since 20270117_return_cost_taken_off_once):
 *     totalCogs keeps the cost the bill was sold at and the return's lines
 *     carry the cost restored, so the lines are taken off here.
 *   - cost_reversed > 0 (every return before 20270117, and a return whose
 *     line row was not written): process_sales_return already took that
 *     cost off totalCogs, so the return is NOT taken off again.
 * The rule keys on the stored rows, not on a date, so it is right before and
 * after the migration is applied.
 *
 * A bill with no stored cost (totalCogs missing or 0, and no return lowered
 * it) keeps the report's old fallback, passed in as fallbackCost (batch
 * consumption, else items x costPrice), with nothing taken off for returns,
 * as before.
 *
 * Display arithmetic only: how a sale is costed does not change.
 */

const num = (v) => {
  const n = Number(v);
  return Number.isFinite(n) ? n : 0;
};
const r2 = (n) => Math.round(n * 100) / 100;

/** The cost one return takes off its bill: its lines, unless it already lowered totalCogs. */
export function returnCostToTakeOff(ret) {
  if (!ret || num(ret.cost_reversed) > 0) return 0;
  let cost = 0;
  for (const li of ret.sales_return_items || []) {
    if (!li || li.deleted_at) continue;
    cost += num(li.quantity) * num(li.cost_price);
  }
  return r2(cost);
}

/**
 * @param totalCogs     sales.totalCogs of the bill
 * @param returns       the bill's live sales_returns rows, each with
 *                      cost_reversed and sales_return_items(quantity, cost_price, deleted_at)
 * @param fallbackCost  () => number, the report's cost for a bill with no stored cost
 */
export function billCostAfterReturns(totalCogs, returns, fallbackCost) {
  const list = Array.isArray(returns) ? returns : [];
  const stored = Number(totalCogs);
  const lowered = list.some((r) => num(r?.cost_reversed) > 0);
  if (!(Number.isFinite(stored) && stored > 0) && !lowered) {
    return typeof fallbackCost === 'function' ? num(fallbackCost()) : 0;
  }
  const takeOff = list.reduce((acc, r) => acc + returnCostToTakeOff(r), 0);
  return r2(num(stored) - takeOff);
}

/** sale_id -> its returns. A return with no sale (a plain credit note) belongs to no bill. */
export function returnsBySale(returns) {
  const out = {};
  for (const r of returns || []) {
    if (!r || !r.sale_id) continue;
    (out[r.sale_id] ||= []).push(r);
  }
  return out;
}
