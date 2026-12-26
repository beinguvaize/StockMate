import React, { useState } from 'react';
import { ChevronRight } from 'lucide-react';
import SidePanel from '../../../components/ui/SidePanel';
import Dialog from '../../../components/ui/Dialog';
import { Button } from '../../../components/ui/button';
import { formatCurrency, formatShortDateTime, formatTime } from '../../../lib/utils';
import {
  isRefused, isShift, describeItem, refusalInfo, parseStockRefusal, tillOf, billLabel, cashierOf, whenOf,
  whenLabel, supportRef, shiftLines, methodWord, refusedProductId, dealtWithLabel, writeErrorText,
  paidInFullOnTill, totalDifference, returnCut, notCountedReason,
} from '../../../lib/tillBills';

/**
 * One till bill in the shared side panel (452 px), as the approved mockup:
 * what happened first (money impact first), what to do, the figures, a small
 * grey code for support, the action pinned in the footer.
 *
 * Writes: only `onResolve(note)` (till_exception_resolve). "Add stock",
 * "Correct stock", "Collect payment" and "Open bill" only open existing
 * pages; nothing here touches stock, money or a sale.
 */
const money = (v) => formatCurrency(Number(v) || 0);
const n = (v) => { const x = Number(v); return Number.isFinite(x) ? x : 0; };
const qty = (v) => { const x = n(v); return Number.isInteger(x) ? String(x) : String(Math.round(x * 1000) / 1000); };

const Box = ({ tone, children }) => {
  const cls = {
    bad: 'bg-bad-soft text-bad-text',
    good: 'bg-good-soft text-good-text',
    info: 'bg-info-soft text-info-text',
    warn: 'bg-amber-soft text-amber-text',
  }[tone];
  return <div className={`rounded-xl px-3.5 py-3 text-[13px] leading-[1.5] ${cls}`} data-tone={tone}>{children}</div>;
};

const Heading = ({ children }) => (
  <h4 className="mt-5 mb-2 font-tight text-[11px] font-semibold uppercase tracking-[0.07em] text-mute">{children}</h4>
);

const Row = ({ label, children, strong }) => (
  <div className="flex items-baseline justify-between gap-3 py-1.5 border-b border-sep last:border-b-0 text-[13px]">
    <span className="text-body">{label}</span>
    <span className={`tabular-nums text-right ${strong ? 'font-tight font-semibold text-ink' : 'text-ink-2'}`}>{children}</span>
  </div>
);

const Steps = ({ steps }) => (
  <ol className="list-decimal pl-5 space-y-1.5 text-[13px] text-ink-2 leading-[1.5]">
    {steps.map((s, i) => <li key={i}>{s}</li>)}
  </ol>
);

const Code = ({ item, extra }) => (
  <p className="mt-5 font-tight text-[11.5px] text-mute">
    {[item.code || item.kind, extra, `ref ${supportRef(item.id)}`].filter(Boolean).join(' · ')}
  </p>
);

const tillName = (p) => (p ? `Counter ${p.replace(/^[A-Z]/, '')} (${p})` : 'the till');

// ── refused ──────────────────────────────────────────────────────────────
function RefusedBody({ item, lk, till }) {
  const p = item.payload || {};
  const info = refusalInfo(item);
  const paidInFull = paidInFullOnTill(item);
  const isReturn = item.op === 'RETURN';
  const { title } = describeItem(item, lk);
  const stock = item.code === 'NEGATIVE_STOCK_BLOCKED' ? parseStockRefusal(item.message) : null;
  const payments = Array.isArray(p.payments) ? p.payments.filter((x) => String(x?.method).toUpperCase() !== 'CREDIT') : [];
  const paid = payments.reduce((s, x) => s + n(x.amount), 0);
  const lines = Array.isArray(p.lines) ? p.lines : [];
  const customer = p.customer_id ? (lk.clients?.[p.customer_id] || 'A customer of this shop') : 'Walk-in';
  const onTill = till ? `On ${tillName(till)}, open Waiting bills, pick this bill and choose Send again. It books itself and leaves this list.` : null;
  const steps = (stock
    ? [`Add the stock for ${stock.name} (a purchase or a stock count).`, onTill || info.todo[1]]
    : info.todo.map((s) => (s.startsWith('Then on the till') && onTill ? onTill : s)))
    .concat(paidInFull ? []
      : isReturn ? 'Settled? Set it aside: this return stays out of your books for good.'
        : 'Not wanted? Set it aside: it stays out of your books for good.');
  const isBill = !item.op || item.op === 'SALE';

  return (
    <>
      <Box tone="bad">
        <b className="font-tight font-semibold">{title}.</b>{' '}
        {stock && <>The bill needed {qty(stock.want)} {stock.name} and the books had {qty(Math.max(0, n(stock.have)))}. Your shop stops sales below zero, so this bill was not booked. </>}
        {!stock && <>{info.sub ? `${info.sub}. ` : ''}{paidInFull ? '' : isBill ? 'This bill was not booked. ' : isReturn ? 'This return was not booked. ' : 'The server did not do it. '}</>}
        {paidInFull && 'That money is not in your sales.'}
        {isBill && !paidInFull && paid > 0 && <>The customer paid {money(paid)}{payments.length === 1 ? (String(payments[0].method).toUpperCase() === 'CASH' ? ' in cash' : ` by ${methodWord(payments[0].method)}`) : ''}; that money is not in your sales.</>}
        {isBill && paid <= 0 && p.client_total != null && <>Its total, {money(p.client_total)}, is not in your sales.</>}
      </Box>
      {!stock && item.message && <p className="mt-2 text-[12px] text-mute">The server said: {item.message}</p>}

      <Heading>What to do</Heading>
      <Steps steps={steps} />

      {/* A till sends only product and quantity for a return: no price, no customer. */}
      {lines.length > 0 && (
        <>
          <Heading>{isReturn ? 'The return as the till sent it' : 'The bill as the till sent it'}</Heading>
          <table className="w-full text-[13px]">
            <thead>
              <tr className="text-mute font-tight text-[11.5px]">
                <th className="text-left font-semibold pb-1.5">Item</th>
                <th className="text-right font-semibold pb-1.5">{isReturn ? 'Quantity' : 'Qty × rate'}</th>
                {!isReturn && <th className="text-right font-semibold pb-1.5">GST</th>}
                {!isReturn && <th className="text-right font-semibold pb-1.5">Value</th>}
              </tr>
            </thead>
            <tbody>
              {lines.map((l, i) => (
                <tr key={i} className="border-t border-sep">
                  <td className="py-1.5 pr-2 text-ink">{l.name || lk.products?.[l.product_id] || l.product_id}</td>
                  <td className="py-1.5 text-right tabular-nums text-ink-2 whitespace-nowrap">{qty(l.qty)}{!isReturn && <> × {money(l.unit_price)}</>}</td>
                  {!isReturn && <td className="py-1.5 text-right tabular-nums text-ink-2">{qty(l.gst_rate)}%</td>}
                  {!isReturn && <td className="py-1.5 text-right tabular-nums text-ink">{money(n(l.qty) * n(l.unit_price) - n(l.line_discount))}</td>}
                </tr>
              ))}
            </tbody>
          </table>
          <div className="mt-2">
            {n(p.bill_discount) > 0 && <Row label="Bill discount">{money(p.bill_discount)}</Row>}
            {p.client_total != null && <Row label="Till's total" strong>{money(p.client_total)}</Row>}
            {payments.length > 0 && (
              <Row label="Paid">
                {payments.map((x) => `${methodWord(x.method)} ${money(x.amount)}`).join(' + ')}
                {p.cash_tendered != null && n(p.cash_tendered) > 0 ? ` · handed ${money(p.cash_tendered)}` : ''}
              </Row>
            )}
            {!isReturn && <Row label="Customer">{customer}</Row>}
            <Row label="Tried">{n(item.attempts) === 1 ? 'Once' : `${item.attempts} times`}{item.last_at ? ` · last ${formatTime(item.last_at)}` : ''}</Row>
          </div>
        </>
      )}
      <Code item={item} />
    </>
  );
}

// ── flagged ──────────────────────────────────────────────────────────────
function FlaggedBody({ item, lk, onOpenBill }) {
  const d = item.detail || {};
  const booked = item.sale_id ? lk.tillSales?.[item.sale_id]?.server_total : null;
  const isReturn = item.op === 'RETURN';
  const returned = d.server_total ?? d.amount;
  const bookedLine = isReturn
    ? <>This return is in your books{returned != null ? `: ${money(returned)}` : ''}. </>
    : booked != null ? <>This bill is in your books: {money(booked)}. </> : <>This bill is in your books. </>;
  const offline = d.offline || (item.sale_id && lk.tillSales?.[item.sale_id]?.offline);
  let body = null;

  switch (item.kind) {
    case 'STOCK_BELOW_ZERO': {
      const lines = Array.isArray(d.lines) ? d.lines : [];
      body = (
        <>
          <Box tone="good">{bookedLine}Nothing is missing. {lines.length === 1 ? 'One item' : `${lines.length} items`} sold more than your stock showed, so the stock figure is now wrong.</Box>
          <Heading>What happened</Heading>
          <table className="w-full text-[13px]">
            <thead><tr className="text-mute font-tight text-[11.5px]">
              <th className="text-left font-semibold pb-1.5">Item</th><th className="text-right font-semibold pb-1.5">Books had</th>
              <th className="text-right font-semibold pb-1.5">Sold</th><th className="text-right font-semibold pb-1.5">Short</th>
            </tr></thead>
            <tbody>
              {lines.map((l, i) => (
                <tr key={i} className="border-t border-sep">
                  <td className="py-1.5 text-ink">{l.name || l.product_id}</td>
                  <td className="py-1.5 text-right tabular-nums">{qty(Math.max(0, n(l.had)))}</td>
                  <td className="py-1.5 text-right tabular-nums">{qty(l.sold)}</td>
                  <td className="py-1.5 text-right tabular-nums text-amber-text font-semibold">{qty(l.short)}</td>
                </tr>
              ))}
            </tbody>
          </table>
          <p className="mt-2 text-[12.5px] text-body">Stock now shows 0, not below zero.{offline ? ' The till was offline, so it could not check.' : ''}</p>
          <Heading>What to do</Heading>
          <Steps steps={['Count the shelf. If there is stock, correct it to what you count.', 'If a purchase was not entered, enter it now.']} />
        </>
      );
      break;
    }
    case 'TOTAL_DIFFERS': {
      const by = totalDifference(d);
      const diff = Math.abs(by);
      const cut = returnCut(item);
      if (cut) {
        const credit = cut.method === 'CREDIT';
        const drawer = cut.method === 'CASH' && by !== 0 ? ` The drawer holds ${money(diff)} ${by > 0 ? 'less' : 'more'} than your books say.` : '';
        body = (
          <>
            <Box tone={by > 0 ? 'warn' : 'good'}>{bookedLine}Goods worth {money(cut.goods)} came back, but {cut.unpaid ? `only ${money(cut.booked)} was left of the money paid on this bill` : `the bill had only ${money(cut.booked)} left to give back`}.</Box>
            <Heading>The figures</Heading>
            <Row label="Worth of the goods">{money(cut.goods)}</Row>
            <Row label="Booked" strong>{money(cut.booked)}</Row>
            {cut.paid !== null && <Row label={credit ? 'Credit the till gave' : 'Till paid'}>{money(cut.paid)}</Row>}
            <Heading>What to do</Heading>
            <Steps steps={[
              by > 0 && (credit
                ? `Tell the customer: the till gave ${money(diff)} more credit than the bill had left. It is not on their account.`
                : `Till paid ${money(diff)} more than ${cut.unpaid ? 'was left of the money paid on this bill' : 'the bill had left'}: enter it by hand. It is not in your books.${drawer}`),
              by < 0 && !credit && `The till paid ${money(diff)} less than was booked.${drawer}`,
              cut.unpaid ? 'Look at the payments and the earlier returns of this bill.' : 'Look at the earlier returns of this bill.',
            ].filter(Boolean)} />
          </>
        );
        break;
      }
      body = isReturn ? (
        <>
          <Box tone="good">{bookedLine}The server works out every refund itself from the bill. It came to {money(diff)} {by > 0 ? 'less' : 'more'} than the till's.</Box>
          <Heading>The two figures</Heading>
          <Row label="Till's refund">{money(d.client_total)}</Row>
          <Row label="Booked" strong>{money(d.server_total)}</Row>
          <Row label="Difference">{money(diff)}</Row>
          <p className="mt-3 text-[13px] text-ink-2">
            {diff <= 0.02
              ? 'A paisa or two is rounding; nothing to do.'
              : `${String(d.refund_method || '').toUpperCase() === 'CREDIT' ? '' : `If it was paid in cash, the drawer holds ${money(diff)} ${by > 0 ? 'less' : 'more'} than your books say. `}Tell support: the till and the server are working refunds out differently.`}
          </p>
        </>
      ) : (
        <>
          <Box tone="good">{bookedLine}The server works out every total itself from the prices on the bill. It came to {money(diff)} {by > 0 ? 'less' : 'more'} than the till printed.</Box>
          <Heading>The two figures</Heading>
          <Row label="Till printed">{money(d.client_total)}</Row>
          <Row label="Booked" strong>{money(d.server_total)}</Row>
          <Row label="Difference">{money(diff)}</Row>
          <p className="mt-3 text-[13px] text-ink-2">
            {diff <= 0.02
              ? 'A paisa or two is rounding; nothing to do. If you see bigger differences often, tell support: the till and the server are working totals out differently.'
              : 'The server\'s total was booked. If the shop\'s GST setting was changed around that time, that is most likely the reason; the customer was charged the till\'s total. If not, tell support: the till and the server are working totals out differently.'}
          </p>
        </>
      );
      break;
    }
    case 'CREDIT_LIMIT_PASSED': {
      const who = (d.customer_id && lk.clients?.[d.customer_id]) || 'The customer';
      const over = n(d.owed_before) + n(d.this_bill_adds) - n(d.limit);
      body = (
        <>
          <Box tone="good">{who} is past their credit limit. The bill was made while the till was offline, so the limit could not be checked. The bill is booked.</Box>
          <Heading>Figures</Heading>
          <Row label="Owed before this bill">{money(d.owed_before)}</Row>
          <Row label="This bill adds">{money(d.this_bill_adds)}</Row>
          <Row label="Credit limit">{money(d.limit)}</Row>
          <Row label="Over the limit by" strong>{money(Math.max(0, over))}</Row>
          <Heading>What to do</Heading>
          <p className="text-[13px] text-ink-2">Collect a payment, or raise the limit on the client.</p>
        </>
      );
      break;
    }
    case 'TENDER_BOOKED_DIFFERENTLY': {
      const pays = Array.isArray(d.payments) ? d.payments : [];
      body = (
        <>
          <Box tone="good">{bookedLine}{describeItem(item, lk).title}. The whole payment was booked as {methodWord(d.booked_as)}.</Box>
          <Heading>Figures</Heading>
          {pays.map((p, i) => <Row key={i} label={`Paid by ${methodWord(p.method)}`}>{money(p.amount)}</Row>)}
          <Row label="Bill total">{money(d.total)}</Row>
          <Row label="Booked as" strong>{methodWord(d.booked_as)}</Row>
          <p className="mt-3 text-[13px] text-ink-2">The exact split is kept with the bill and counted in the shift&apos;s expected drawer.</p>
        </>
      );
      break;
    }
    case 'SALE_TIME_NOT_KEPT':
      body = (
        <>
          <Box tone="good">{bookedLine}Its time was more than 60 days old or more than 10 minutes ahead, so it is booked on its own date but timed when it arrived.</Box>
          <Heading>Figures</Heading>
          <Row label="Time on the bill">{formatShortDateTime(d.billed_at)}</Row>
          <Row label="Booked on" strong>{formatShortDateTime(d.booked_date)}</Row>
          <Row label="Arrived">{formatShortDateTime(d.server_time)}</Row>
          <p className="mt-3 text-[13px] text-ink-2">If this happens often, check the date and time on the till PC.</p>
        </>
      );
      break;
    case 'SHIFT_NOT_COUNTED': {
      const m = String(d.refund_method || '').toUpperCase();
      body = (
        <>
          <Box tone="good">{bookedLine}{notCountedReason(d)}, so no shift counts it.</Box>
          <Heading>What to do</Heading>
          <p className="text-[13px] text-ink-2">
            {m === 'CREDIT' ? 'Nothing: it was kept as credit, so no money moved.'
              : isReturn && d.amount != null ? `When you look at the shift of the till that made this return, ${!m || m === 'CASH' ? 'the drawer' : `the ${methodWord(m)} figure`} will be ${money(d.amount)} below what the shift expects. This return is the reason.`
                : 'When you look at that till\'s shift, remember that this one is not in its expected figures.'}
          </p>
        </>
      );
      break;
    }
    case 'GST_SETTING_CHANGED': {
      const { sub } = describeItem(item, lk);
      body = (
        <>
          <Box tone="good">{bookedLine}{sub}. It was booked the way it was made, so the total is the one the customer was charged.</Box>
          <Heading>What to do</Heading>
          <p className="text-[13px] text-ink-2">Nothing for this bill. If the setting was changed by mistake, correct it in Settings.</p>
        </>
      );
      break;
    }
    case 'REFUND_NOT_ALLOWED':
      body = (
        <>
          <Box tone="good">{bookedLine}{describeItem(item, lk).sub}. Only the owner, or a login allowed to edit Sales, may pay money back.</Box>
          <Heading>What to do</Heading>
          <p className="text-[13px] text-ink-2">Ask who paid it back and why. If this login should be able to, give it the right to edit Sales.</p>
        </>
      );
      break;
    case 'DUPLICATE_DIFFERS':
      body = isReturn ? (
        <Box tone="good">{bookedLine}The till sent this return again with something different in it. The first copy stays booked; the second was kept for you and not booked. If the second is the right one, call support with the code below.</Box>
      ) : (
        <Box tone="good">{bookedLine}The till sent this bill again with different lines or payments. The first copy stays booked; the second was kept for you and not booked. If the second is the right one, call support with the code below.</Box>
      );
      break;
    default:
      body = <Box tone="good">{bookedLine}{describeItem(item, lk).title}.</Box>;
  }

  return (
    <>
      {body}
      {item.sale_id && (!item.op || item.op === 'SALE') && (
        <button type="button" onClick={() => onOpenBill?.(item.sale_id)}
          className="m-press mt-4 flex w-full items-center justify-between rounded-pill bg-tile px-4 py-2.5 text-[13px] text-ink-2 hover:bg-well">
          <span>Bill</span>
          <span className="flex items-center gap-1 font-tight font-semibold text-ink">Open bill {item.bill_no}<ChevronRight size={14} /></span>
        </button>
      )}
      <Code item={item} />
    </>
  );
}

// ── shift ────────────────────────────────────────────────────────────────
function ShiftBody({ item, lk, cashier }) {
  const d = item.detail || {};
  const shift = lk.shifts?.[item.ref_id] || {};
  const lines = shiftLines(d);
  const cash = lines.find((l) => l.method === 'CASH');
  const missing = Math.max(0, n(d.bills_on_till) - n(d.bills_on_server));
  return (
    <>
      {d.provisional ? (
        <Box tone="info"><b className="font-tight font-semibold">Not final yet.</b> The till had {qty(d.bills_on_till)} bills, the server has {qty(d.bills_on_server)}. The expected figure will change when the last {missing} arrive, and this clears itself if it then matches.</Box>
      ) : (
        <Box tone="warn">
          {cash && cash.difference
            ? <>Cash was {money(Math.abs(cash.difference))} {cash.difference < 0 ? 'short' : 'over'} at close. {cashier || 'The cashier'} counted {money(cash.counted)} in the drawer. From the bills the server has for this shift, {money(cash.expected)} was expected.</>
            : <>The drawer count did not match what the server expects for this shift.</>}
        </Box>
      )}
      <Heading>{d.provisional ? 'Expected and counted, so far' : 'Expected and counted'}</Heading>
      <table className="w-full text-[13px]">
        <thead><tr className="text-mute font-tight text-[11.5px]">
          <th className="text-left font-semibold pb-1.5">Paid by</th><th className="text-right font-semibold pb-1.5">Expected</th>
          <th className="text-right font-semibold pb-1.5">Counted</th><th className="text-right font-semibold pb-1.5">Difference</th>
        </tr></thead>
        <tbody>
          {lines.map((l) => (
            <tr key={l.method} className="border-t border-sep">
              <td className="py-1.5 text-ink">{methodWord(l.method)}</td>
              <td className="py-1.5 text-right tabular-nums">{money(l.expected)}</td>
              <td className="py-1.5 text-right tabular-nums">{money(l.counted)}</td>
              <td className={`py-1.5 text-right tabular-nums ${l.difference ? 'font-semibold text-amber-text' : 'text-mute'}`}>
                {l.difference ? `${l.difference < 0 ? '−' : '+'}${money(Math.abs(l.difference))}` : '0'}
              </td>
            </tr>
          ))}
        </tbody>
      </table>
      <div className="mt-3">
        {shift.opened_at && <Row label="Shift">{formatShortDateTime(shift.opened_at)}{shift.closed_at ? ` to ${formatTime(shift.closed_at)}` : ''}</Row>}
        {shift.opening_cash != null && <Row label="Opening cash">{money(shift.opening_cash)}</Row>}
        <Row label="Bills">{qty(d.bills_on_till)} on the till · {qty(d.bills_on_server)} on the server</Row>
      </div>
      <p className="mt-3 text-[12.5px] text-body">
        {d.provisional
          ? 'Usually nothing to do: wait for the till to send its last bills.'
          : 'Expected cash = opening cash + cash payments. Credit and voided bills are left out. A drawer count writes no money anywhere: the books are not changed.'}
      </p>
      <Code item={item} extra={d.provisional ? 'provisional' : null} />
    </>
  );
}

// ── the panel ────────────────────────────────────────────────────────────
export default function TillBillPanel({
  item, lookups = {}, devicePrefix = {}, now = new Date(), onClose, onResolve,
  onAddStock, onCorrectStock, onCollect, onOpenBill,
}) {
  const [note, setNote] = useState('');
  const [confirming, setConfirming] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState(null);
  if (!item) return null;
  const lk = lookups;
  const refused = isRefused(item);
  const done = item.status === 'RESOLVED';
  const till = tillOf(item, devicePrefix);
  const cashier = cashierOf(item, lk);
  const when = whenLabel(whenOf(item, lk), now);
  const offline = item.payload?.offline || item.detail?.offline || (item.op !== 'RETURN' && item.sale_id && lk.tillSales?.[item.sale_id]?.offline);
  const subtitle = [till ? tillName(till) : null, cashier, when, offline ? 'made offline' : null].filter(Boolean).join(' · ');
  const eyebrow = done ? 'Dealt with' : refused ? 'Refused · not in your books' : isShift(item) ? 'Flagged · shift close' : 'Flagged · booked';
  const title = isShift(item) ? `${till ? tillName(till) : 'Till'} shift${cashier ? ` · ${cashier}` : ''}` : item.op === 'RETURN' || item.op === 'VOID' ? billLabel(item) : `Bill ${billLabel(item)}`;
  const productId = refused ? refusedProductId(item, lk) : null;
  const stockProduct = item.kind === 'STOCK_BELOW_ZERO' ? item.detail?.lines?.[0]?.product_id : null;
  const provisional = item.kind === 'SHIFT_DIFFERENCE' && !!item.detail?.provisional;

  const run = async () => {
    setBusy(true);
    setError(null);
    const r = await onResolve(refused ? note : null);
    if (r?.ok) return;   // the page closes the panel and re-reads the list
    setBusy(false);
    setConfirming(false);
    if (!r?.ok) setError(writeErrorText(r?.error));
  };

  const footer = done ? null : (
    <div>
      {refused && (
        <label className="block mb-3">
          <span className="block mb-1 font-tight text-[12px] font-semibold text-ink-2">Note for set aside (optional)</span>
          <textarea value={note} onChange={(e) => setNote(e.target.value)} rows={2} maxLength={500}
            aria-label="Note for set aside (optional)"
            className="w-full resize-none rounded-xl bg-well px-3 py-2 text-[13px] text-ink outline-none placeholder:text-mute focus:shadow-[inset_0_0_0_2px_var(--color-ink)]" />
        </label>
      )}
      {error && <div role="alert" className="mb-3"><Box tone="warn">{error}</Box></div>}
      <div className="flex gap-2 [&>*]:flex-1">
        {refused ? (
          <>
            {productId && <Button onClick={() => onAddStock?.(productId)}>Add stock</Button>}
            <Button variant="secondary" disabled={busy} onClick={() => { setError(null); setConfirming(true); }}>Set aside</Button>
          </>
        ) : (
          <>
            {item.kind === 'STOCK_BELOW_ZERO' && <Button variant="secondary" onClick={() => onCorrectStock?.(stockProduct)}>Correct stock</Button>}
            {item.kind === 'CREDIT_LIMIT_PASSED' && item.detail?.customer_id && (
              <Button variant="secondary" onClick={() => onCollect?.(item.detail.customer_id)}>Collect payment</Button>
            )}
            <Button variant={provisional ? 'secondary' : 'default'} disabled={busy} onClick={run}>
              {busy ? 'Saving' : 'Mark as seen'}
            </Button>
          </>
        )}
      </div>
    </div>
  );

  return (
    <>
      <SidePanel open onClose={onClose} eyebrow={eyebrow} title={title} subtitle={subtitle} footer={footer}>
        {done && (
          <div className="mb-4"><Box tone="good">
            <b className="font-tight font-semibold">{dealtWithLabel(item)}</b>
            {item.resolved_at ? ` · ${formatShortDateTime(item.resolved_at)}` : ''}
          </Box></div>
        )}
        {refused ? <RefusedBody item={item} lk={lk} till={till} />
          : isShift(item) ? <ShiftBody item={item} lk={lk} cashier={cashier} />
          : <FlaggedBody item={item} lk={lk} onOpenBill={onOpenBill} />}
      </SidePanel>
      <Dialog open={confirming} onClose={() => !busy && setConfirming(false)} title={item.op === 'RETURN' ? 'Set this return aside?' : 'Set this bill aside?'} width={420}
        footer={<>
          <Button variant="secondary" disabled={busy} onClick={() => setConfirming(false)}>Cancel</Button>
          <Button disabled={busy} onClick={run}>{busy ? 'Saving' : 'Set aside'}</Button>
        </>}>
        <p className="text-[13.5px] text-ink-2">{item.op === 'RETURN' ? 'This return stays out of your books.' : 'This bill stays out of your books. The till keeps it in Waiting bills.'}</p>
        {note.trim() && <p className="mt-2 text-[12.5px] text-body">Note: {note.trim()}</p>}
      </Dialog>
    </>
  );
}
