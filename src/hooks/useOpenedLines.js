import { useEffect, useRef, useState } from 'react';
import { linesAbout, linesOfSupplier, takeShown } from '../lib/billPaymentNotes';

const linesHere = (tenantId, { about, supplier }) => [...linesAbout(tenantId, about), ...(supplier ? linesOfSupplier(tenantId, supplier) : [])];
const read = (readAgain, onRead) => (async () => readAgain(onRead && { onRead }))().catch((err) => console.error('[payments] the lists could not be read again:', err));

/**
 * The same read when a Pay dialog is opened straight from a list (`opened`: what is paid, or null). The dialog does
 * not wait for it: true says that its figures are to follow the list, until that read is in. What changes later is
 * for the check at Pay, as in any dialog. The line stays: a dialog alone does not show the payment.
 */
export function useReadBeforePay({ tenantId, opened, about = [], supplier = null, readAgain }) {
  const [reads, setReads] = useState(null);   // null | 'going' | 'in'
  useEffect(() => {
    const on = !!opened && linesHere(tenantId, { about, supplier }).length > 0;
    setReads(on ? 'going' : null);
    if (!on) return undefined;
    let mine = true;
    read(readAgain, () => { if (mine) setReads('in'); mine = false; });   // told again when a failed one is tried again
    return () => { mine = false; };
  // eslint-disable-next-line react-hooks/exhaustive-deps -- once for each dialog opened
  }, [tenantId, opened]);
  // It came in with the lists of that read, perhaps in one render: that render still follows, and is the last one.
  useEffect(() => { if (reads === 'in') setReads(null); }, [reads]);
  return reads !== null;
}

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
    if (opened && readAgain && linesHere(tenantId, { about, supplier }).length) read(readAgain);
  // eslint-disable-next-line react-hooks/exhaustive-deps -- once for each one opened
  }, [tenantId, opened]);
  useEffect(() => { takeShown(said.current, { purchases: purchases || [], payments: supplierPayments || [] }); }, [tenantId, opened, purchases, supplierPayments]);
}
