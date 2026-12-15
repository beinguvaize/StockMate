import React from 'react';

/**
 * Delivery details that could not be written to their bill's invoice yet
 * (lib/deliveryDetails): kept on this device, said plainly, with Try again.
 * Discard is the person's choice only; nothing is dropped on its own.
 */
const short = (id) => String(id || '').replace(/^INV-/, '').slice(-6).toUpperCase();

export default function HeldDeliveryBanner({ held = [], busy = null, onRetry, onDiscard }) {
  if (!held.length) return null;
  return (
    <div className="mb-3 space-y-2">
      {held.map((h) => (
        <div key={h.invoiceId} role="alert" data-testid="held-delivery"
          className="flex items-center gap-3 rounded-xl bg-bad-soft px-3.5 py-2.5 text-[12.5px] text-ink-2">
          <span className="size-2 shrink-0 rounded-full bg-bad" aria-hidden="true" />
          <span className="min-w-0 flex-1">
            <b className="font-semibold text-ink">Delivery details for bill …{short(h.saleId || h.invoiceId)} are not on the invoice yet.</b>{' '}
            {h.words || 'They are kept on this device.'}
            {h.fields?.delivery_address ? <span className="block text-mute">Address: {h.fields.delivery_address}</span> : null}
          </span>
          <button type="button" disabled={busy === h.invoiceId} onClick={() => onRetry?.(h)}
            className="shrink-0 font-tight font-semibold text-bad-text underline underline-offset-2 disabled:opacity-50">
            {busy === h.invoiceId ? 'Sending…' : 'Try again'}
          </button>
          <button type="button" disabled={busy === h.invoiceId} onClick={() => onDiscard?.(h)}
            className="shrink-0 text-mute underline underline-offset-2 disabled:opacity-50">
            Discard
          </button>
        </div>
      ))}
    </div>
  );
}
