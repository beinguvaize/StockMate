import React, { useState } from 'react';
import { useDialogClose } from '../../../../hooks/useDialogClose';
import { Button } from '../../../../components/ui/button';
import { CloseButton } from '../../../../components/ui/SidePanel';

// Restaurant modifier picker — choose options for a dish before it hits the cart.
const ModifierSheet = ({ product, onCancel, onConfirm, currencySymbol = '₹' }) => {
  useDialogClose(onCancel);
  const groups = Array.isArray(product.modifier_groups) ? product.modifier_groups : [];
  const [sel, setSel] = useState({}); // groupId -> { optName: true }

  const toggle = (g, optName) => {
    setSel(prev => {
      const cur = prev[g.id] || {};
      if (g.multi) return { ...prev, [g.id]: { ...cur, [optName]: !cur[optName] } };
      return { ...prev, [g.id]: { [optName]: true } }; // single-choice
    });
  };

  const chosen = [];
  groups.forEach(g => {
    (g.options || []).forEach(o => { if (sel[g.id]?.[o.name]) chosen.push({ name: o.name, price: Number(o.price) || 0, group: g.name }); });
  });
  const addPrice = chosen.reduce((s, o) => s + o.price, 0);
  const total = (Number(product.sellingPrice) || 0) + addPrice;

  return (
    <div className="fixed inset-0 z-[120] flex items-center justify-center p-4">
      <div className="m-scrim absolute inset-0 bg-[rgba(17,20,24,0.28)]" onClick={onCancel} aria-hidden="true" />
      <div role="dialog" aria-modal="true" aria-label={product.name}
        className="m-dialog relative w-full max-w-sm bg-surface rounded-[18px] shadow-[0_24px_60px_-20px_rgba(17,20,24,0.45)] overflow-hidden max-h-[85vh] flex flex-col">
        <div className="flex items-start justify-between gap-3 px-[22px] pt-5 pb-3">
          <div className="min-w-0 break-words">
            <h3 className="font-tight text-[18px] font-semibold tracking-[-0.01em] text-ink">{product.name}</h3>
            <p className="mt-0.5 text-[13px] text-body">Choose options</p>
          </div>
          <CloseButton onClick={onCancel} />
        </div>
        <div className="px-[22px] pb-4 space-y-4 overflow-y-auto">
          {groups.map(g => (
            <div key={g.id}>
              <div className="font-tight text-[11px] font-semibold uppercase tracking-[0.07em] text-mute mb-2">
                {g.name} {g.multi && <span className="font-ui font-normal normal-case tracking-normal">· choose any</span>}
              </div>
              <div className="space-y-1.5">
                {(g.options || []).map(o => {
                  const on = !!sel[g.id]?.[o.name];
                  return (
                    <button key={o.name} type="button" onClick={() => toggle(g, o.name)} aria-pressed={on}
                      className={`m-press w-full flex items-center justify-between px-3.5 py-2.5 rounded-pill text-[13.5px] ${
                        on ? 'bg-surface shadow-[inset_0_0_0_2px_var(--color-ink)]' : 'shadow-[inset_0_0_0_1px_var(--color-line)] hover:bg-tile'
                      }`}>
                      <span className="font-tight font-semibold text-ink">{o.name}</span>
                      <span className="tabular-nums text-[12.5px] text-mute">{o.price > 0 ? `+${currencySymbol}${o.price}` : ''}</span>
                    </button>
                  );
                })}
              </div>
            </div>
          ))}
        </div>
        <div className="px-[22px] pt-1 pb-5">
          <Button size="lg" className="w-full" onClick={() => onConfirm(chosen)}>
            Add · <span className="tabular-nums">{currencySymbol}{total}</span>
          </Button>
        </div>
      </div>
    </div>
  );
};

export default ModifierSheet;
