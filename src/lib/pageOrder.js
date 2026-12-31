/**
 * The order a table is paged in when nothing else orders it. Ids are random, so
 * `id` alone jumbles a list: each table is ordered by its own date or name, then
 * by when the row was entered, and `id` only breaks ties (pages need a total
 * order, or a row is skipped or read twice at a page boundary).
 */
const DATED = ['date', 'created_at'];
const NAMED = ['name'];

const COLUMNS = {
  sales: DATED, expenses: DATED, purchases: DATED, client_payments: DATED, sales_returns: DATED,
  account_transactions: DATED, invoices: DATED, routes: ['date'],
  sale_batch_consumption: ['created_at'], budgets: ['period', 'category'],
  payroll: ['processed_at', 'created_at'], product_batches: ['received_date', 'created_at'], sale_item_serials: ['created_at'],
  products: NAMED, clients: NAMED, suppliers: NAMED, employees: NAMED, users: NAMED, vehicles: NAMED,
  // No `id` column: their own keys instead.
  inventory_balances: ['product_id', 'location_id'], stock_unverified_cost: ['received_date', 'batch_id'],
};
const NO_ID = new Set(['inventory_balances', 'stock_unverified_cost']);

/** `query` ordered for paging `table`. */
export const inPageOrder = (query, table) => [...(COLUMNS[table] || []), ...(NO_ID.has(table) ? [] : ['id'])]
  .reduce((q, col) => q.order(col), query);
