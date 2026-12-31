import React from 'react';
import { Users } from 'lucide-react';
import Dialog from '../ui/Dialog';
import { Button } from '../ui/button';
import { money } from '../../lib/clientView';
import { duplicateWords } from '../../lib/duplicateClient';
import { cn } from '../../lib/utils';
import { ClientAvatar } from './parts';

/**
 * Duplicate client warning (approved mockup duplicate-client-warning).
 *
 *   one match   Web 1: the client with their balance, Add anyway beside
 *               "Open <name>" (or "Use <name> on this bill" at the counter).
 *   more        Phone 2: each row has its own button, Add anyway is the only
 *               button below. Up to 3 rows, then "and N more".
 *
 * Amber, never red: this is "check this", not an error. Never blocks:
 * Add anyway always saves, Close (or Esc) goes back with nothing lost.
 *
 *   action = 'open' (Add Client page) | 'use' (counter sale quick add)
 */
const MAX_ROWS = 3;

const Why = ({ children }) => (
  <span className="mr-1 mt-1 inline-block rounded-pill bg-amber-soft px-[7px] py-[2px] font-tight text-[10.5px] font-semibold text-amber-text">{children}</span>
);

export default function DuplicateClientDialog({ matches, action = 'open', cur = '₹', onPick, onAddAnyway, onClose }) {
  const open = !!matches?.length;
  if (!open) return null;
  const words = duplicateWords(matches, { action });
  const one = matches.length === 1;
  const shown = matches.slice(0, MAX_ROWS);
  const more = matches.length - shown.length;
  const pickLabel = (c) => (action === 'use' ? `Use ${c.name} on this bill` : `Open ${c.name}`);

  // A label too long for the card on a phone is cut with "…"; a shorter one stays whole.
  const cut = one && pickLabel(matches[0].client).length > 18 ? 'min-w-0' : '';

  return (
    <Dialog open={open} onClose={onClose} width={520} label={words.title}
      header={(
        <div className="flex items-start gap-3.5">
          <span aria-hidden="true" className="grid h-10 w-10 shrink-0 place-items-center rounded-full bg-amber-soft text-amber-text"><Users size={19} /></span>
          <div className="min-w-0">
            <h3 className="font-tight text-[18px] font-semibold leading-[1.3] tracking-[-0.02em]">{words.title}</h3>
            <p className="mt-1 text-[13.5px] text-body">{words.sub}</p>
          </div>
        </div>
      )}
      footer={(
        <div className={cn('flex items-center gap-2.5', cut)}>
          <p className="flex-1 text-[12px] font-medium leading-[1.45] text-body">{words.fine}</p>
          <Button variant="secondary" onClick={onAddAnyway}>Add anyway</Button>
          {one && <Button className={cut} onClick={() => onPick(matches[0].client)}><span className="truncate">{pickLabel(matches[0].client)}</span></Button>}
        </div>
      )}>
      <div className="rounded-[12px] border border-line bg-surface px-3.5" data-testid="duplicate-client-list">
        {shown.map(({ client: c, sameName, samePhone }) => {
          const owes = Number(c.outstanding_balance) || 0;
          const small = one
            ? [c.phone, c.address].filter(Boolean).join(' · ')
            : [c.phone, owes > 0 ? `Owes ${money(owes, cur)}` : c.address].filter(Boolean).join(' · ');
          return (
            <div key={c.id ?? c.name} className="flex items-center gap-[11px] border-b border-sep py-[11px] last:border-b-0">
              <ClientAvatar name={c.name} size="lg" />
              <div className="min-w-0 flex-1">
                <b className="block truncate font-tight text-[14.5px] font-semibold">{c.name}</b>
                {small && <small className="block truncate text-[12px] tabular-nums text-mute">{small}</small>}
                {sameName && <Why>Same name</Why>}
                {samePhone && <Why>Same phone</Why>}
              </div>
              {one ? (
                <div className="shrink-0 text-right">
                  <small className="block text-[11px] font-medium text-mute">Owes</small>
                  <b className="font-tight text-[14.5px] font-semibold tabular-nums">{money(owes, cur)}</b>
                </div>
              ) : (
                <Button size="sm" onClick={() => onPick(c)} aria-label={pickLabel(c)}>{action === 'use' ? 'Use' : 'Open'}</Button>
              )}
            </div>
          );
        })}
      </div>
      {more > 0 && <p className="mt-2 text-[12px] text-mute">and {more} more</p>}
    </Dialog>
  );
}
