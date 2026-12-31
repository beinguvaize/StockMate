/**
 * A report whose rows could not all be read says so and shows no total.
 * Every report read tells the page (CompleteReads) when it came up short.
 */
import { createContext, useContext, useEffect, useId } from 'react';

/** Far above any shop today; a read that reaches it is reported as short. */
export const REPORT_CEILING = 50000;

export const ReportReads = createContext(null);

const NOUNS = { sales: 'bills', purchases: 'purchases', expenses: 'expenses', invoices: 'invoices', client_payments: 'payments' };

export const shortMessage = (table, read, total) => {
  const noun = NOUNS[table] || 'records';
  return `This report could not read all ${noun}: ${read} of at least ${Math.max(read, total || 0)} read.`;
};

/** The server's row count for the same query, or null when it will not say. */
export async function countRows(build) {
  try {
    const { count, error } = await build({ count: 'exact', head: true });
    return error ? null : count;
  } catch { return null; }
}

/** Tell the page this read is short (`problem`), with how to read it again. */
export function useShortRead(problem, retry) {
  const tell = useContext(ReportReads);
  const key = useId();
  useEffect(() => {
    if (!tell || !problem) return undefined;
    tell(key, { problem, retry });
    return () => tell(key, null);
  }, [tell, key, problem, retry]);
}
