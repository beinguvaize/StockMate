import { useEffect } from 'react';
import { shadowPayRun } from '../lib/rustcore/payrollShadow';

/**
 * The Rust core's second opinion on a pay run (lib/rustcore/payrollShadow): the
 * demo shop with its browser switch on, and nowhere else. It shows nothing and
 * changes nothing.
 *
 * One check for each new answer from the server, with the lists as they are at
 * that moment. A later change to the staff or the pay runs brings a new answer,
 * so an old answer is never held against a newer list.
 *
 * @param records the saved pay runs, or null while they are not known
 */
export function usePayRunCheck(tenantId, run, { employees, records }) {
  useEffect(() => {
    if (run) shadowPayRun(tenantId, run, { employees, records });
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [run]);
}
