import React, { useState } from 'react';
import { useNavigate } from 'react-router-dom';
import { X } from 'lucide-react';
import { useAuth } from '../../context/AuthContext';
import { useTenant } from '../../context/TenantContext';
import { useTillSummary } from '../../hooks/useTillBills';
import { canReviewTillBills, showsRefusedBanner, refusedBannerText } from '../../lib/tillBills';

/**
 * One quiet line on Sales while a bill from a desktop till is refused (not in
 * the books). Flagged-only shops see nothing here: the menu count is enough.
 * Closing it hides it until the refused count changes (this tab session).
 * Reads the menu's shared answer (useTillSummary): no request of its own.
 */
const hiddenKey = (tenantId) => `till_banner_hidden:${tenantId}`;
const readHidden = (tenantId) => { try { return sessionStorage.getItem(hiddenKey(tenantId)); } catch { return null; } };

export function TillRefusedBannerView({ summary, hiddenAt, onReview, onClose }) {
  if (!showsRefusedBanner(summary)) return null;
  if (hiddenAt != null && String(hiddenAt) === String(summary.refusedOpen)) return null;
  return (
    <div role="status" data-testid="till-refused-banner"
      className="m-rise mb-3 flex items-center gap-3 rounded-xl bg-bad-soft px-3.5 py-2.5 text-[13px] text-ink-2">
      <span className="size-2 shrink-0 rounded-full bg-bad" aria-hidden="true" />
      <span className="min-w-0 flex-1">{refusedBannerText(summary)}</span>
      <button type="button" onClick={onReview} className="shrink-0 font-tight font-semibold text-bad-text underline underline-offset-2">
        Review till bills
      </button>
      <button type="button" onClick={onClose} aria-label="Hide until it changes" title="Hide until it changes"
        className="m-press shrink-0 grid size-6 place-items-center rounded-full text-mute hover:bg-white/60">
        <X size={14} />
      </button>
    </div>
  );
}

export default function TillRefusedBanner() {
  const navigate = useNavigate();
  const { currentUser } = useAuth();
  const { currentTenantId } = useTenant();
  const { data } = useTillSummary(currentTenantId, { enabled: canReviewTillBills(currentUser) });
  const [hiddenAt, setHiddenAt] = useState(() => readHidden(currentTenantId));
  return (
    <TillRefusedBannerView summary={data} hiddenAt={hiddenAt}
      onReview={() => navigate('/sales/till-bills')}
      onClose={() => {
        const v = String(data?.refusedOpen ?? '');
        try { sessionStorage.setItem(hiddenKey(currentTenantId), v); } catch { /* private window */ }
        setHiddenAt(v);
      }} />
  );
}
