// Salaries in the money reports.
//
// A pay run writes one Salary expense a person (payroll_id set); its payroll
// row carries no `amount`. So the salaries are already in the expenses, and a
// payroll figure of 0 beside them says nothing was paid. A row of the old
// shape, with an amount of its own, still counts.

/** Pay rows that move money. */
export const payrollWithMoney = (rows) => (rows || []).filter((p) => Number(p.amount));

/** An expense that is money paid to employees. */
export const isSalaryExpense = (e) => !!e.payroll_id || ['salary', 'payroll'].includes(String(e.category || '').trim().toLowerCase());
