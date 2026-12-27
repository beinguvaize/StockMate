import { useEffect, useRef } from 'react';
import { linesAbout, linesOfSupplier, takeShown } from '../lib/billPaymentNotes';

/**
 * "The earlier payment has its answer now. Look at what is paid": once the person has opened what it is
 * about, and this tab's own list shows that payment, it has done its work. Opened with an older list, it stays.
 *
 * opened: the id of the bill or supplier that is open now, or null. about: the lines of that bill, or the
 * supplier's key (supplierKey).
 *
 * readAgain: the page's own refetch. A list read under a minute ago is used again as it is (lib/tableStore), and
 * then the person looks for a payment that is not there. So with such a line on the screen the lists are read
 * once when it is opened; without one, nothing is asked. supplier: also for a line on one of their bills.
 */
export function useOpenedLines({ tenantId, opened, about, purchases, supplierPayments, readAgain = null, supplier = null }) {
  const said = useRef([]);   // what was on the screen when it was opened: one said later has not been read yet
  useEffect(() => {
    said.current = opened ? linesAbout(tenantId, about) : [];
    if (!opened || !readAgain || !(said.current.length || (supplier && linesOfSupplier(tenantId, supplier).length))) return;
    (async () => readAgain())().catch((err) => console.error('[payments] the lists could not be read again:', err));
  // eslint-disable-next-line react-hooks/exhaustive-deps -- once for each one opened
  }, [tenantId, opened]);
  useEffect(() => { takeShown(said.current, { purchases: purchases || [], payments: supplierPayments || [] }); }, [tenantId, opened, purchases, supplierPayments]);
}
