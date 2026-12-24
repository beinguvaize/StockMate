import { useEffect, useState } from 'react';
import { allOps, getActiveOwner, opBelongsTo } from '../lib/offline/outbox';
import { onSyncCycle } from '../lib/offline/syncEngine';
import { localFirstEnabled } from '../lib/offline/mode';
import { refusedPayments } from '../lib/refusedPayments';
import { noteRefusals } from '../lib/refusalNotes';

const NONE = new Map();

/**
 * This shop's payments the server would not record, by bill id
 * (lib/refusedPayments). Reads the queue when the page opens, after every sync
 * and when the tab is shown again. A shop that queues nothing has none.
 */
export function useRefusedPayments(tenantId) {
  const [found, setFound] = useState(NONE);
  useEffect(() => {
    if (!localFirstEnabled()) { setFound(NONE); return undefined; }
    let on = true;
    const read = async () => {
      const ops = await allOps();
      const owner = getActiveOwner();
      const noted = noteRefusals(ops);
      if (on) setFound(refusedPayments(ops.filter((op) => opBelongsTo(op, owner)), noted));
    };
    read();
    const stop = onSyncCycle(read);
    document.addEventListener('visibilitychange', read);
    return () => { on = false; stop(); document.removeEventListener('visibilitychange', read); };
  }, [tenantId]);
  return found;
}
