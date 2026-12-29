import React, { useEffect, useState } from 'react';
import { ArrowLeft } from 'lucide-react';
import { Button } from '../../../components/ui/button';

/**
 * Edit bill opens when three things have answered: the shop's profile, whether the server
 * keeps purchase GST, and whether it keeps bill totals with GST. The form works its amounts
 * out once from these, so one that is not known yet must never look like a "no".
 *
 *   taxColumns, billGst  true | false, or null: not answered
 *   business             the shop's profile; one without an id is a stand-in
 *   askGst               asks the server the two questions again
 *   readProfile          reads the profile again; null: the shop has none
 *   children(known)      the form, with { taxColumns, billGst, business } as they were when
 *                        it opened. They stay so until it closes.
 */
export default function EditBillWaits({ taxColumns, billGst, business, askGst, readProfile, title, subtitle, onCancel, children }) {
  const [noProfile, setNoProfile] = useState(false);
  const [known, setKnown] = useState(null);
  const [slow, setSlow] = useState(false);
  const gstOpen = taxColumns === null || billGst === null;
  const shopOpen = !business?.id && !noProfile;
  if (!known && !gstOpen && !shopOpen) setKnown({ taxColumns, billGst, business });

  const ask = () => {
    if (gstOpen) askGst?.();
    if (shopOpen) {
      Promise.resolve(readProfile?.()).then((row) => { if (!row) setNoProfile(true); })
        .catch((e) => console.error('[purchases] shop profile could not be read for Edit bill:', e));
    }
  };
  useEffect(() => {
    if (known) return undefined;
    ask();
    const t = setTimeout(() => setSlow(true), 5000);
    return () => clearTimeout(t);
  // eslint-disable-next-line react-hooks/exhaustive-deps -- once, when the bill is opened
  }, []);

  if (known) return children(known);
  return (
    <div data-testid="edit-bill-waits">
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
          {slow ? 'The server has not answered yet. The bill opens as soon as it does.' : 'Reading your shop\'s GST settings…'}
        </span>
        <Button type="button" variant="secondary" onClick={ask}>Try again</Button>
      </div>
    </div>
  );
}
