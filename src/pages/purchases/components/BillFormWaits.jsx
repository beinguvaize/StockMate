import React, { useEffect, useRef, useState } from 'react';
import { ArrowLeft } from 'lucide-react';
import { Button } from '../../../components/ui/button';
import { couldNotLeave, noConnection, noNetwork } from '../../../lib/purchaseGstAnswers';

// Longer than the 30 s after which the client cuts a request off, so an earlier ask has ended.
const ASK_AGAIN_MS = 35000;

/**
 * New purchase and Edit bill open when three things have answered: the shop's profile, whether
 * the server keeps purchase GST, and whether it keeps bill totals with GST. Both forms take
 * their GST settings once from these, so one that is not known yet must never look like a "no".
 *
 * The profile is read again each time: the one at hand can be this device's saved copy, from
 * before a setting was changed. Only with no network does that copy count, and the form then
 * says so; for the other two usePurchases gives what this device remembers. A server that is
 * slow, or that answers anything else, is waited for, and asked again
 * at a calm pace while this screen is up.
 *
 *   taxColumns, billGst  true | false, or null: not answered
 *   tenantId             the open shop; nothing is asked before it is known
 *   business             the shop's profile as the app has it now; one without an id is a stand-in
 *   askGst               asks the server the two questions again
 *   readProfile          reads the profile: the row, or null when the shop has none
 *   children(known)      the form, with { taxColumns, billGst, business, noProfile, savedCopy } as
 *                        they were when it opened. They stay so until it closes.
 */
export default function BillFormWaits({ taxColumns, billGst, tenantId, business, askGst, readProfile, title, subtitle, onCancel, children }) {
  const [shop, setShop] = useState(null);
  const [known, setKnown] = useState(null);
  const [slow, setSlow] = useState(false);
  const [asks, setAsks] = useState(0);
  const atHand = useRef(business);
  useEffect(() => { atHand.current = business; }, [business]);
  const gstOpen = taxColumns === null || billGst === null;
  const answer = shop || (readProfile ? null : { business, noProfile: false });
  if (!known && !gstOpen && answer) setKnown({ taxColumns, billGst, ...answer });

  const copyIfNoNetwork = async () => {
    if (await noNetwork() && atHand.current?.id) setShop((had) => had || { business: atHand.current, noProfile: false, savedCopy: true });
  };
  const ask = async () => {
    if (!tenantId) return;
    if (gstOpen) askGst?.();
    if (answer) return;
    if (noConnection()) copyIfNoNetwork();   // beside the read: that one may never end
    try {
      const row = await readProfile();
      setShop({ business: row || atHand.current, noProfile: !row });
    } catch (e) {
      console.error('[purchases] shop profile could not be read for a bill:', e);
      if (couldNotLeave(e)) copyIfNoNetwork();
    }
  };
  useEffect(() => {
    if (known) return undefined;
    ask();
    const t = setTimeout(() => setSlow(true), 5000);
    const again = setTimeout(() => setAsks((n) => n + 1), ASK_AGAIN_MS);
    return () => { clearTimeout(t); clearTimeout(again); };
  // eslint-disable-next-line react-hooks/exhaustive-deps -- when the page is opened for this shop, and at each new ask
  }, [tenantId, asks, !known]);

  if (known) return children(known);
  return (
    <div data-testid="bill-form-waits">
      <div className="mb-[18px] flex flex-wrap items-center gap-3.5">
        <button type="button" onClick={onCancel}
          className="m-press inline-flex items-center gap-1.5 font-tight text-[13px] font-semibold text-body hover:text-ink">
          <ArrowLeft size={15} /> Bills
        </button>
        <h3 className="font-tight text-[20px] font-semibold tracking-[-0.02em]">{title}</h3>
        {subtitle && <span className="text-[12px] text-mute">{subtitle}</span>}
      </div>
      <div role="status" className="flex flex-wrap items-center gap-3 rounded-[14px] border border-line bg-surface px-5 py-[18px] text-[13.5px] text-body">
        <span className="min-w-0 flex-1">
          {slow ? 'The server has not answered yet. This page opens as soon as it does.' : 'Reading your shop\'s GST settings…'}
        </span>
        <Button type="button" variant="secondary" onClick={() => setAsks((n) => n + 1)}>Try again</Button>
      </div>
    </div>
  );
}
