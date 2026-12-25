import { useEffect, useMemo, useState } from 'react';
import { supabase } from '../../lib/supabase';
import { useTenant } from '../../context/TenantContext';
import { invoiceNo } from '../../lib/vehiclesView';

/**
 * The invoice numbers of an open trip's stops, by invoice id. The page holds
 * only the deliveries still to be made, so the number of a delivered one is
 * read here. Until it is there, or if it cannot be read, there is no entry.
 */
export function useStopInvoiceNumbers(stops, deliveryInvoices) {
  const { currentTenantId } = useTenant();
  const [read, setRead] = useState({});
  const here = useMemo(() => Object.fromEntries((deliveryInvoices || []).map((i) => [i.id, invoiceNo(i)])), [deliveryInvoices]);
  const missing = [...new Set((stops || []).map((s) => s.invoice_id).filter((id) => id && !here[id] && !read[id]))].sort().join('\n');

  useEffect(() => {
    if (!missing || !currentTenantId) return undefined;
    let on = true;
    (async () => {
      let data; let error;
      try {
        ({ data, error } = await supabase.from('invoices').select('id, invoice_number')
          .eq('tenant_id', currentTenantId).in('id', missing.split('\n')));
      } catch (thrown) { error = thrown || new Error('no reason given'); }
      if (error) { console.warn('[deliveries] the invoice numbers of the stops could not be read:', error); return; }
      const found = (data || []).filter((i) => i.invoice_number);
      if (on && found.length) setRead((was) => ({ ...was, ...Object.fromEntries(found.map((i) => [i.id, invoiceNo(i)])) }));
    })();
    return () => { on = false; };
  }, [missing, currentTenantId]);

  return { ...read, ...here };
}
