// The Staff report's view of saved pay runs.
//
// process_payroll_run saves one row a run: total_net, items (one line a person:
// employeeId, employeeName, netPay), period and processed_at. A row of the old
// shape holds one person: employeeId, month and amount.

const num = (v) => Number(v) || 0;

/** What a run paid out. */
export const runTotal = (run) => num(run.total_net) || num(run.amount);

/** One row per person paid, carrying the run's date, period and author. */
export function payLines(runs) {
  return (runs || []).flatMap((run) => {
    const shared = { processed_at: run.processed_at, processed_by: run.processed_by };
    const items = Array.isArray(run.items) ? run.items : [];
    if (!items.length) {
      return [{ ...shared, id: run.id, employeeId: run.employeeId, employeeName: run.employeeId || '', period: run.period || run.month || '', amount: runTotal(run) }];
    }
    return items.filter((i) => num(i.netPay) > 0).map((i) => ({
      ...shared, id: `${run.id}-${i.employeeId}`, employeeId: i.employeeId, employeeName: i.employeeName || i.employeeId || '', period: run.period || '', amount: num(i.netPay),
    }));
  });
}
