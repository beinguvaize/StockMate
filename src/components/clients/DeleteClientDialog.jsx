import React, { useEffect, useState } from 'react';
import { Trash2 } from 'lucide-react';
import Dialog from '../ui/Dialog';
import { Button } from '../ui/button';
import HoldButton from '../motion/HoldButton';
import { money } from '../../lib/clientView';
import { ClientAvatar } from './parts';

/**
 * Delete client (approved mockups clients-16; Client Account W6a and W6c).
 *
 *   W6a  nothing owed either way: today's dialog, hold the button to confirm,
 *        with the line that past bills and payments are not deleted.
 *   W6c  owes money, or holds an advance: BLOCKED (owner's choice). No delete
 *        button: Close, and Record a payment when they owe. The server refuses
 *        it as well (20270105_c), so another device or an old screen cannot.
 *
 * `onDelete(client)` returns null when done, or the reason it was not, which
 * is shown in red while the client stays (the server's own sentence, e.g.
 * when the balance on screen was out of date).
 * `onCollect(client)`, when given, is the W6c "Record a payment" button.
 */
export default function DeleteClientDialog({ client, cur = '₹', onDelete, onClose, onCollect }) {
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');
  useEffect(() => { setBusy(false); setError(''); }, [client?.id]);
  if (!client) return null;
  const out = Number(client._out ?? client.outstanding_balance) || 0;
  const owes = out >= 0.01;
  const advance = out <= -0.01;
  if (owes || advance) return <ClientDeleteBlocked client={client} cur={cur} out={out} onClose={onClose} onCollect={onCollect} />;

  const go = async () => {
    setBusy(true); setError('');
    const err = await onDelete(client);
    setBusy(false);
    if (err) setError(err); else onClose();
  };
  return (
    <Dialog open={!!client} onClose={busy ? () => {} : onClose} width={440} label={`Delete ${client.name}`}
      header={(
        <div className="flex items-center gap-3">
          <ClientAvatar name={client.name} size="lg" />
          <div className="min-w-0">
            <h3 className="font-tight text-[18px] font-semibold tracking-[-0.01em]">Delete {client.name}?</h3>
            <p className="mt-0.5 text-[13px] text-body">Settled · nothing owed either way</p>
          </div>
        </div>
      )}>
      <p className="text-[14px] text-ink-2">The client is taken off your Clients list. Their past bills and payments are not deleted. Hold the button for a moment to confirm.</p>
      {error
        ? <p role="alert" className="mt-3 rounded-[10px] bg-bad-soft px-3 py-2 text-[12.5px] text-bad-text break-words">The client could not be deleted: {error}</p>
        : <p className="mt-2 text-[12px] text-mute">If it cannot be deleted, the reason shows here in red and the client stays.</p>}
      <div className="mt-5 flex gap-2 [&>*]:flex-1">
        <Button variant="secondary" onClick={onClose} disabled={busy}>Cancel</Button>
        <HoldButton onConfirm={go} disabled={busy} title="Hold 1.5s to delete this client"
          className="inline-flex h-10 items-center justify-center rounded-pill bg-bad-soft px-[18px] font-tight text-[13.5px] font-semibold text-bad-text">
          <Trash2 size={15} /> {busy ? 'Deleting…' : 'Hold to delete'}
        </HoldButton>
      </div>
    </Dialog>
  );
}

/** W6c: owes money or holds an advance, so it cannot be deleted (no hooks: tested as is). */
export function ClientDeleteBlocked({ client, cur = '₹', out, onClose, onCollect }) {
  const owes = out >= 0.01;
  const bills = client._facts?.unpaid?.length || null;
  return (
    <Dialog open onClose={onClose} width={440} label={`${client.name} cannot be deleted yet`}
      header={(
        <div className="flex items-center gap-3">
          <ClientAvatar name={client.name} size="lg" />
          <div className="min-w-0">
            <h3 className="font-tight text-[18px] font-semibold tracking-[-0.01em]">{client.name} cannot be deleted yet</h3>
            <p className="mt-0.5 text-[13px] text-body">{owes ? `Owes you ${money(out, cur)}` : `${money(-out, cur)} paid in advance`}</p>
          </div>
        </div>
      )}>
      <p className="text-[14px] text-ink-2" data-testid="delete-client-blocked">
        {owes
          ? `They still owe you ${money(out, cur)}${bills ? ` on ${bills} ${bills === 1 ? 'bill' : 'bills'}` : ''}. Collect it, or settle the account, then delete.`
          : `They have ${money(-out, cur)} paid in advance. Use it on a bill or pay it back, then delete.`}
        {' '}A client with money owed either way stays on your list so the amount is not lost.
      </p>
      <div className="mt-5 flex gap-2 [&>*]:flex-1">
        <Button variant="secondary" onClick={onClose}>Close</Button>
        {owes && onCollect && <Button onClick={() => onCollect(client)}>Record a payment</Button>}
      </div>
    </Dialog>
  );
}
