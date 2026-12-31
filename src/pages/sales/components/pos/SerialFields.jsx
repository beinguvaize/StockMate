import React from 'react';
import { formatQtyWithUnit } from '../../../../lib/units';
import { cn } from '../../../../lib/utils';

const fieldCls = 'w-full h-9 rounded-[10px] bg-surface px-3 text-[13.5px] text-ink tabular-nums shadow-[inset_0_0_0_1px_var(--color-line)] outline-none transition-shadow duration-(--dur-press) placeholder:text-mute focus:shadow-[inset_0_0_0_2px_var(--color-ink)]';
const secHead = 'font-tight text-[11px] font-semibold uppercase tracking-[0.07em] text-mute';

/** IMEI / serial capture for serialised lines: the same fields as before, moved. */
export default function SerialFields({ serialLines, lineImeis, setImei, unitOf }) {
  if (!serialLines.length) return null;
  return (
      <div className="mt-3 rounded-xl bg-amber-soft p-3.5">
        <div className={cn(secHead, 'text-amber-text mb-2')}>IMEI or serial number</div>
        <div className="space-y-3">
          {serialLines.map(l => (
            <div key={l.uid}>
              <div className="font-tight text-[12.5px] font-semibold text-ink mb-1">{l.name} · {formatQtyWithUnit(l.quantity, unitOf(l.productId))}</div>
              <div className="space-y-1.5">
                {Array.from({ length: Math.max(1, Math.ceil(l.quantity)) }).map((_, idx) => (
                  <input
                    key={idx}
                    value={(lineImeis[l.uid] || [])[idx] || ''}
                    onChange={e => setImei(l.uid, idx, e.target.value)}
                    inputMode="numeric"
                    aria-label={`${l.name}, unit ${idx + 1} IMEI or serial`}
                    placeholder={`Unit ${idx + 1}, scan or type the IMEI or serial`}
                    className={fieldCls}
                  />
                ))}
              </div>
            </div>
          ))}
        </div>
      </div>
  );
}
