# Desktop server contract, step B

Customer payments, expenses and cash book entries from the desktop app, and
till bills for named customers.

**Proposal. Nothing here is built.** No code before the owner answers two
questions of the Rust desktop plan (section 9):

- **1:** may back-office work be done offline at all? If no, these kinds take
  `offline: false` only.
- **6:** is work by staff who were removed meanwhile accepted with a flag? If
  no, `STAFF_REMOVED` becomes a refusal, for every kind.

The call, the answers, sending twice, the order and the general codes are in
`docs/desktop-server-contract.md`. This page has only what is new.

## 1. For all three kinds

| | |
|---|---|
| `amount` | Text, rupees, above 0, at most 2 decimals. More decimals: refused, not rounded |
| `date` | `YYYY-MM-DD`, the shop's day. Left out: the day of `client_at` in India. Later than that day: refused |
| `method` | `CASH`, `UPI`, `CARD`, `BANK`, `CHEQUE`. Never `CREDIT` |
| Unknown field in `body` | Refused, so a spelling fault is not lost in silence |
| The record's id | Made by the server from the shop and `op_id`, and returned as `ref_id`. The PC does not choose it: ids and the web's own send-twice guard are shared by all shops |
| `number` | null. None of the three has a number |

`DESKTOP_BODY_INVALID` is the refusal for a bad field; the message names it.

## 2. `CLIENT_PAYMENT`: money received from a customer

```json
{ "client_id": "…", "amount": "500.00", "method": "UPI", "date": "2026-12-24",
  "bills": ["<sale id>", "…"], "notes": "" }
```

`bills` are the ticked bills, in order. May be left out: oldest bills first.

Runs `settle_client_payment`, as the web does: one receipt for the whole
amount, spread over the bills by the server; the rest is an advance. The cash
book, the journal and the customer's balance follow from its triggers.

`data`: `{ "on_bills": [{ "sale_id", "amount" }], "advance": "0.00" }`

| Code | Refused or flag | When |
|---|---|---|
| `DESKTOP_CLIENT_UNKNOWN` | refused | Not a customer of this shop |
| `DESKTOP_CLIENT_DELETED` | refused | Deleted meanwhile. Restore or add the customer, then send again |
| `PAYMENT_BILL_SKIPPED` | flag | A ticked bill is not known, voided, deleted or another customer's. The money is still booked for this customer, on the other ticked bills, then the oldest. `detail` lists the skipped bills and why |

The money was already taken, so a bad tick never refuses the payment. The kind
checks each bill first and passes on only the good ones: today's function
refuses the whole payment for one bad bill.

**On the PC:** a payment waits for its customer and its bills to be sent. If a
bill is refused, the payment goes anyway.

## 3. `EXPENSE`

```json
{ "category": "Rent", "amount": "12000.00", "method": "BANK", "date": "2026-12-24",
  "note": "", "gst_rate": "18", "gst_amount": "1830.51", "vendor_gstin": null,
  "location_id": null, "exclude_from_pl": false }
```

Only `category`, `amount` and `method` are required. Writes one `expenses`
row; the cash book and the journal follow from its triggers, as on the web.

| Code | Refused or flag | When |
|---|---|---|
| `DESKTOP_LOCATION_UNKNOWN` | refused | `location_id` is not a location of this shop |

A category that no longer exists is kept as text, as today.

Bill photos, monthly (repeating) expenses and changes to a saved expense are
not in this step.

## 4. `CASH_ENTRY`: money in or out, by hand

```json
{ "account_id": "…", "direction": "OUT", "amount": "250.00", "method": "CASH",
  "date": "2026-12-24", "note": "Owner took cash" }
```

Writes one `account_transactions` row with `ref_type = 'MANUAL'`. No other
`ref_type` is accepted: those rows belong to bills, payments, transfers, loans
and the day close.

| Code | Refused or flag | When |
|---|---|---|
| `DESKTOP_ACCOUNT_UNKNOWN` | refused | Not an account of this shop |
| `ACCOUNT_REMOVED` | flag | The account was deleted meanwhile. Booked on it |

Transfers between accounts are step C. Loan payments stay online.

## 5. Till bills for named customers

**No new kind.** They stay with `till_process_sale`, which already takes
`customer_id`, part payment, and an offline bill above the credit limit
(flag `CREDIT_LIMIT_PASSED`). See `docs/till-server-contract.md`, section 6.

- A customer added at the PC is sent before the first bill that names them.
- **One gap:** a part-paid credit bill paid by UPI or card is booked as CASH
  and flagged `TENDER_BOOKED_DIFFERENTLY`. With step B the PC can send the
  bill unpaid, then a `CLIENT_PAYMENT` with the true method and that bill
  ticked. It needs question 1 below answered first.

## 6. For whoever builds it

- Three functions: `_desktop_do_client_payment`, `_desktop_do_expense`,
  `_desktop_do_cash_entry`. One migration, with undo.
- `desktop_send` runs as its owner, so table policies do not apply inside it.
  Each function checks that every id in `body` belongs to `p_ctx.tenant_id`,
  and that the login has the right its web screen asks for
  (`DESKTOP_NOT_ALLOWED`, refused).
- The code of a refusal is read from the start of the message (`CODE: words`).
  `settle_client_payment` and the payment trigger put theirs in the hint. So
  check first and raise the codes on this page; anything missed comes back as
  `SERVER_REFUSED`.
- `settle_client_payment` answers `duplicate: true` if its id was used. Under
  `desktop_send` that must not happen: treat it as an error, not as done.
- The web's Till bills page needs words for the three kinds, their flags and
  their refusals before the first one goes live. It calls an unknown row a
  "Bill".
- Tests, on DEV, rolled back: sent twice; two at once; same id, other content;
  another shop's customer, bill, account and location; each refusal and flag;
  a removed login; a restore in between; and for each kind the cash book, the
  journal and the customer's balance equal to the same work done on the web.

## 7. Still open

1. **Shift close.** The server's expected cash is opening cash plus the
   shift's bills. Money collected on account, an expense or a cash entry from
   the same drawer is not in it, so the shift would show a difference.
   Proposal: an optional `shift_id` on the three kinds, counted at close.
2. **A day already closed.** Cash that arrives from an offline PC can carry the
   date of a day the shop has closed in the Day Book. No server rule was found
   that stops this. Proposal: book it and flag `DAY_ALREADY_CLOSED`.
