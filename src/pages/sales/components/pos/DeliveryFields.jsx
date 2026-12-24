import React from 'react';
import { MapPin, Calendar, MessageSquare, Check } from 'lucide-react';
import { cn } from '../../../../lib/utils';
import { nameBlur } from '../../../../lib/shopTextStyle';

const fieldCls = 'w-full h-9 rounded-[10px] bg-surface px-3 text-[13.5px] text-ink tabular-nums shadow-[inset_0_0_0_1px_var(--color-line)] outline-none transition-shadow duration-(--dur-press) placeholder:text-mute focus:shadow-[inset_0_0_0_2px_var(--color-ink)]';

/** Delivery address, zone, date, fee and notes: the same fields as before, moved. */
export default function DeliveryFields({ deliveryDetails, setDeliveryDetails, client }) {
  return (
    <div className="mt-2.5 rounded-xl border border-line p-3.5 space-y-3">
      {/* Address — pre-filled from client, user can pick or override */}
      <div>
        <label htmlFor="co-del-address" className="flex items-center gap-1 mb-1.5 font-tight text-[12.5px] font-semibold text-ink-2">
          <MapPin size={12} /> Delivery address
        </label>
        {/* Client address shortcut */}
        {client && (() => {
          return client?.address && deliveryDetails.address !== client.address ? (
            <button
              type="button"
              data-card
              onClick={() => setDeliveryDetails(p => ({ ...p, address: client.address }))}
              className="m-press w-full mb-2 flex items-center gap-2 px-3 py-2.5 rounded-xl bg-amber-soft text-left hover:bg-amber-soft/70"
            >
              <MapPin size={13} className="text-amber-text shrink-0" />
              <div className="min-w-0">
                <div className="font-tight text-[12px] font-semibold text-amber-text">Use client address</div>
                <div className="text-[12px] text-ink truncate">{client.address}</div>
              </div>
              <Check size={13} className="text-amber-text shrink-0 ml-auto" />
            </button>
          ) : null;
        })()}
        <textarea onBlur={nameBlur}
          id="co-del-address"
          rows={2}
          placeholder="Full delivery address"
          value={deliveryDetails.address}
          onChange={e => setDeliveryDetails(p => ({ ...p, address: e.target.value }))}
          className={cn(fieldCls, 'h-auto py-2 resize-none')}
        />
      </div>

      <div className="grid grid-cols-2 gap-3">
        <div>
          <label htmlFor="co-del-zone" className="block mb-1.5 font-tight text-[12.5px] font-semibold text-ink-2">Zone or area</label>
          <input id="co-del-zone" type="text" placeholder="e.g. North zone"
            value={deliveryDetails.zone}
            onChange={e => setDeliveryDetails(p => ({ ...p, zone: e.target.value }))}
            className={fieldCls}
          />
        </div>
        <div>
          <label htmlFor="co-del-date" className="flex items-center gap-1 mb-1.5 font-tight text-[12.5px] font-semibold text-ink-2"><Calendar size={12} /> Date</label>
          <input id="co-del-date" type="date"
            value={deliveryDetails.date}
            min={new Date().toISOString().split('T')[0]}
            onChange={e => setDeliveryDetails(p => ({ ...p, date: e.target.value }))}
            className={fieldCls}
          />
        </div>
      </div>

      <div className="grid grid-cols-2 gap-3">
        <div>
          <label htmlFor="co-del-fee" className="block mb-1.5 font-tight text-[12.5px] font-semibold text-ink-2">Delivery fee</label>
          <input id="co-del-fee" type="number" placeholder="0" min="0"
            value={deliveryDetails.fee}
            onChange={e => setDeliveryDetails(p => ({ ...p, fee: e.target.value }))}
            className={fieldCls}
          />
        </div>
        <div>
          <label htmlFor="co-del-notes" className="flex items-center gap-1 mb-1.5 font-tight text-[12.5px] font-semibold text-ink-2"><MessageSquare size={12} /> Notes</label>
          <input id="co-del-notes" type="text" placeholder="e.g. Call before"
            value={deliveryDetails.notes}
            onChange={e => setDeliveryDetails(p => ({ ...p, notes: e.target.value }))}
            className={fieldCls}
          />
        </div>
      </div>
    </div>
  );
}
