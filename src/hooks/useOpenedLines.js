import { useEffect, useRef } from 'react';
import { linesAbout, takeShown } from '../lib/billPaymentNotes';

/**
 * "The earlier payment has its answer now. Look at what is paid": once the person has opened what it is
 * about, and this tab's own list shows that payment, it has done its work. Opened with an older list, it stays.
 *
 * opened: the id of the bill or supplier that is open now, or null. about: the lines of that bill, or the
 * supplier's key (supplierKey). Asks the server for nothing.
 */
export function useOpenedLines({ tenantId, opened, about, purchases, supplierPayments }) {
  const said = useRef([]);   // what was on the screen when it was opened: one said later has not been read yet
  // eslint-disable-next-line react-hooks/exhaustive-deps -- once for each one opened
  useEffect(() => { said.current = opened ? linesAbout(tenantId, about) : []; }, [tenantId, opened]);
  useEffect(() => { takeShown(said.current, { purchases: purchases || [], payments: supplierPayments || [] }); }, [tenantId, opened, purchases, supplierPayments]);
}
