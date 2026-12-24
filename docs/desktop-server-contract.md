# Desktop server contract

How the Rust desktop app sends back-office work to the server, and what it
gets back. Server side: `supabase/migrations/20270254_desktop_ops.sql`.
Tests: `supabase/tests/desktop_ops_test.sql`,
`supabase/tests/desktop_ops_two_at_once_local.sh`.

Bills, voids, returns and shifts made at the till keep their own calls:
`docs/till-server-contract.md`. How to call, the device header and the way
money is written (section 1 there) are the same here.

**Today the server takes no kind of work yet.** Every call answers
`DESKTOP_KIND_UNKNOWN`. Section 6 lists what comes.

## 1. One call: `desktop_send(p_op jsonb) -> jsonb`

```json
{ "op_id": "0b7c…",                         the PC's own id for this work, 8 to 64 letters, digits, - or _
  "kind": "CLIENT_PAYMENT",                 what it is (section 6)
  "device_id": "…",                         registered with till_register
  "staff_id": "…",                          who did it, by PIN; leave out if nobody used a PIN
  "client_at": "2026-12-24T10:05:00+05:30", when it was done, with the offset
  "offline": true,                          was the PC offline when it was done
  "body": { … } }                           the work itself
```

- **Make `op_id` when the work is saved on the PC, and never change it.** Send
  exactly what was saved, every time.
- The server takes the shop and the login from the sign-in. A shop named in the
  call is ignored.
- `offline` may differ between two sends. Everything else must be the same.
- At most 1 MB.

## 2. The answers

| What came back | Meaning | What the PC does |
|---|---|---|
| `ok: true` | Done. `duplicate: true`: it was done before, and this is the answer it got then | Mark confirmed. Take `ref_id`, `number` and `data` from the answer |
| `ok: true, payload_differs: true` | This id was already used for other content. That stands; this copy was not applied and is on the owner's list | Mark confirmed, and log it: it is a fault in the app |
| `ok: false, refused: true` | Nothing was done. The work and the reason are on the owner's list (`exception_id`) | Set it aside with `message`, together with the work that depends on it. Send it again only when the owner asks, with the same id |
| HTTP error, timeout, no answer | Not known | Send the same work with the same id later. Never "Not saved" |

`flags` names what was accepted but needs a look. The owner sees each one.

HTTP errors where sending again at once does not help:

| Code | Do |
|---|---|
| `DESKTOP_OP_INVALID` | A fault in the app. Log it, show it, keep the work |
| `DESKTOP_KIND_UNKNOWN` | The server is older than the app. Keep the work and try once a day |
| `Access denied` | Not signed in, or the login is off. Keep the work until someone of this shop signs in |

## 3. Refusals and flags that any kind can give

| Code | Refused or flag | When |
|---|---|---|
| `DESKTOP_DEVICE_UNKNOWN` | refused | The PC is not registered to this shop |
| `DESKTOP_STAFF_UNKNOWN` | refused | `staff_id` was never in this shop |
| `OP_ID_OTHER_PC` | refused | Another PC of the shop already did work with this id, the same content or not. Ids must be random, so this is a fault in the app or a copied data folder. The owner checks; if it was not done, enter it again as new work |
| `RESTORED_SINCE` | refused | It was done, but the shop was restored from a backup before the PC got the answer. The owner checks whether it is still there. If it is gone, enter it again as new work |
| `SERVER_REFUSED` | refused | A database rule without a code of its own; the reason is in `message` |
| `STAFF_REMOVED` | flag | The person's login was switched off or removed later (the owner still has to confirm this rule) |
| `TIME_NOT_KEPT` | flag | `client_at` is more than 60 days old or more than 10 minutes ahead. The work keeps its own date but is timed when it arrived |
| `DUPLICATE_DIFFERS` | flag | See section 2 |

## 4. Order

One sender per PC, oldest first. New records go before the work that names
them. If one is refused, work that depends on it waits; the rest goes on.

## 5. For whoever adds a kind

Write `_desktop_do_<kind>(p_ctx jsonb, p_body jsonb) RETURNS jsonb`.
`desktop_send` finds it by name; `desktop_send` itself does not change.

- `p_ctx` has `tenant_id`, `op_id`, `device_id`, `prefix`, `made_by`,
  `staff_id`, `offline`, `at` (the time to keep) and `date` (the day in India).
  Take the shop and people from here, never from `p_body`.
- Call the function the web calls. Do not copy its money rules.
- If the event already happened (money taken, goods moved) and only a limit is
  in the way, accept it and return a flag. If it cannot be booked, refuse with
  `RAISE EXCEPTION 'CODE: plain words'`.
- Return `{ "ref_id", "number", "data", "flags": [{ "kind", "message", "detail" }] }`.
- `REVOKE ALL … FROM PUBLIC, anon, authenticated`: only `desktop_send` calls it.
- Do not catch errors: busy, deadlock and cut-off errors must reach the PC as
  HTTP errors.
- Before the first kind goes live, the web's Till bills page needs words for
  it. It calls any row it does not know a "Bill".

## 6. Kinds

| Step | Kinds | State |
|---|---|---|
| A | none: the call, `desktop_ops`, the owner's list | this migration |
| B | customer payments, expenses, cash book, till bills for named customers | not built |
| C | purchases, purchase returns, supplier payments, transfers, stock adjustments | not built |
| D | returns with a credit-note number | not built |
| E | record changes; new products, customers, suppliers | not built |
| F | estimates, orders, Invoice only, numbered per device | not built |

Online only: editing or voiding a document already on the server, GST invoice
numbers given by the server, van routes, manufacturing, payroll, settings,
restore.

## 7. Backups

- `desktop_ops` is **left out** of shop backups on purpose, like `till_sales`.
  A restore refuses a backup that lacks a shop table, so adding one would make
  every older backup useless. `RESTORED_SINCE` covers what follows from that.
- The owner's list (`till_bill_exceptions`) was already out and stays out. A
  restore does not touch it.
- The work itself (payments, purchases and so on) is in backups as always.
