import React from 'react';
import { TimerReset } from 'lucide-react';
import { useNavigate } from 'react-router-dom';
import { useExpiryAtRisk } from '../hooks/useExpiryAtRisk';
import { useTenant } from '../context/TenantContext';

// Dashboard alert: batches expired or expiring within 30 days.
// Hidden entirely when nothing is at risk (or no dated batches exist).
const ExpiryAlertCard = () => {
  const { currentTenantId } = useTenant();
  const navigate = useNavigate();
  // The same read and the same answer as the bell's expiry line
  // (lib/expiryAtRisk): this shop's batches with stock left, expiring on or
  // before 30 days from now. A failed read hides the card, as before (the
  // bell says the read failed); an empty answer hides it too, so it goes as
  // soon as the last at-risk batch is sold or written off.
  const { data } = useExpiryAtRisk(currentTenantId);
  const stats = data && data.total > 0 ? data : null;

  if (!stats) return null;

  // Web redesign: an amber row beside the announcement, with "Review".
  // Same figures and the same destination (Reports, Expiry Tracking).
  const sym = '₹';
  return (
    <button
      type="button"
      data-card
      // In-app navigation. goHref() sets window.location and reloads the whole
      // SPA, which is right for an impersonation switch but heavy for a card.
      onClick={() => navigate('/reports?tab=BUSINESS')}
      title="Open Reports, Expiry Tracking"
      className="m-press w-full min-w-0 text-left flex items-center gap-3 rounded-xl bg-amber-soft py-[11px] pl-3.5 pr-3 text-[13.5px]"
    >
      <span className="grid place-items-center size-7 shrink-0 rounded-lg bg-surface text-amber-text">
        <TimerReset size={15} />
      </span>
      <span className="min-w-0 flex-1 truncate text-ink-2">
        {stats.expired > 0 && <b className="font-tight font-semibold text-ink">{stats.expired} batch{stats.expired === 1 ? '' : 'es'} expired</b>}
        {stats.expired > 0 && stats.soon > 0 && ' and '}
        {stats.soon > 0 && (stats.expired > 0
          ? `${stats.soon} expire within 30 days`
          : <b className="font-tight font-semibold text-ink">{stats.soon} expiring within 30 days</b>)}
        <span className="text-body">, {sym}{Math.round(stats.value).toLocaleString('en-IN')} of stock at risk</span>
      </span>
      <span className="shrink-0 font-tight text-[13px] font-semibold text-amber-text">Review</span>
    </button>
  );
};

export default ExpiryAlertCard;
