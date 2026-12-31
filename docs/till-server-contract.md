# Till server contract

What the Rust till calls on the server, and what it gets back. Server side:
`supabase/migrations/20270184_till_sales.sql` and
`supabase/migrations/20270185_till_shifts_keys_status.sql`. Tests:
`supabase/tests/till_sales_test.sql`, `supabase/tests/till_shifts_keys_test.sql`.
Design it implements: the approved till offline design (decisions 1 to 10).

The till writes no money, stock or accounts entries itself. It sends bills;
the server works out totals, stock, cost, the customer's balance, the cash
book and the GL, exactly as for a web sale.

## 1. How to call

Every call is a Supabase RPC:

```
POST {SUPABASE_URL}/rest/v1/rpc/<function>
apikey: <anon key>
Authorization: Bearer <access token of the signed-in login>
x-bookledger-device: <this till's device id>      (every call; stamps sales.device_id)
Content-Type: application/json

{ "<argument name>": <value>, ... }
```

All ids the till makes are its own (UUID v4 recommended). Money and
quantities may be sent as JSON numbers or as decimal strings (`"341.42"`);
strings are safer for exact paise. Up to 15 digits before and 6 after the
point.

## 2. Three kinds of answer

| What came back | Meaning | What the till does |
|---|---|---|
| HTTP 200, `ok: true` | Done (or already done: `duplicate: true`) | Mark confirmed, remove from the waiting list |
| HTTP 200, `ok: false, refused: true` | The server said no. The bill and the reason are kept on the server (`exception_id`) and the owner sees it | Set the bill aside ("Needs the owner"), keep its follow-ups (void, return) waiting with it, carry on with the rest. Retry only when the owner asks |
| HTTP error (4xx/5xx, timeout, no answer) | Nothing was decided, or the answer was lost | Send the SAME item with the SAME id again later. Never "Not saved" |

HTTP errors that are NOT retry-worthy, because the call itself is malformed:
`TILL_BILL_INVALID` raised before an id could be read (no or bad `sale_id`,
`return_id`, `shift_id`), and `Access denied` (not signed in, or the login
has no shop). Those are bugs or sign-in problems: show them, do not loop.

Passing conditions (deadlock, serialization failure, lock timeout,
statement timeout, out of resources, connection) are always raised as HTTP
errors so the till simply sends again.

## 3. Order of sending

One sender per till, oldest first. A customer made at the till is sent
(normal `clients` insert, own id) before the first bill that names it. A
shift open goes before the shift's bills; the close after them. A void or a
return goes after its bill.

---

## 4. Registration and status

### `till_register(p_device_id uuid, p_label text default null) -> jsonb`

First sign-in on a PC. The till makes `device_id` once and keeps it. Any
login of the shop may call it. Idempotent: the same device always gets the
same prefix; a new install is a new device and gets the next prefix (C1,
C2, ... never handed out twice).

```json
{ "device_id": "…", "kind": "DESKTOP", "prefix": "C1", "label": "Till 1",
  "series": [ { "fy": "26-27", "highest": 194 } ],
  "tenant_id": "…", "key_versions": 1, "server_time": "2026-12-12T05:11:00Z" }
```

`series[].highest` is the highest bill number the server has received from
this till per financial year. Bill numbers are `<prefix>/<yy-yy>/<n>`, for
example `C1/26-27/194`: financial year April to March from the bill's own
date in India, `n` without padding, restarting at 1 every 1 April, at most
16 characters.

Errors (raised): `DEVICE_INVALID`, `DEVICE_LIMIT`, `Access denied`.

### `till_status(p_device_id uuid default null) -> jsonb`

Read only. Call on start and after each reconnect.

```json
{ "server_time": "…", "tenant_id": "…",
  "user": { "id": "…", "name": "…", "roles": ["OWNER"], "is_owner": true, "can_review": true },
  "plan": "PRO", "offline_days": 30, "offline_banner_after_hours": 24,
  "clock_back_limit_hours": 6, "clock_warn_minutes": 10,
  "sale_time_window": { "past_days": 60, "future_minutes": 10 },
  "shop": { "tax_mode": "EXCLUSIVE", "block_negative_stock": true,
            "gst_registration_type": "REGULAR", "state_code": "32" },
  "device": { "device_id": "…", "kind": "DESKTOP", "prefix": "C1", "label": "Till 1",
              "series": [ { "fy": "26-27", "highest": 194 } ],
              "refused_open": 0, "key_versions": 1 } }
```

`offline_days` is the same rule web and phone use: 30 for GROWTH, PRO,
ENTERPRISE (a trial counts as PRO), else 7. Counted from the last time the
till reached the server. `server_time` is what the till compares its clock
with (warn above `clock_warn_minutes`).

---

## 5. Bill maths

### `till_bill_totals(p_lines jsonb, p_bill_discount numeric default 0, p_tax_mode text default 'EXCLUSIVE') -> jsonb`

The exact rule the server books by. The till must implement the same rule
to print the same total. Callable online to check the till's own maths.

Per line: `rate = unit_price` (or, with a line discount,
`ROUND(unit_price - line_discount / qty, 4)`), `value = qty × rate`, exact.
`subtotal = Σ value`. ROUND is half away from zero (0.945 → 0.95,
1.005 → 1.01, 2.675 → 2.68).

| Tax mode | Bill discount `d` | GST | Total |
|---|---|---|---|
| EXCLUSIVE | `min(max(ROUND(disc,2),0), ROUND(subtotal,2))`, split over the lines by value: each share `ROUND(d × value / subtotal, 2)`, the LAST line takes `d − Σ other shares` | `Σ (value − share) × gst%` | `ROUND(subtotal − d + GST, 2)` |
| INCLUSIVE | same split | `Σ net − net / (1 + gst%)`, `net = value − share` | `ROUND(subtotal − d, 2)` |
| NONE | `min(max(ROUND(disc,2),0), subtotal)` | 0 | `ROUND(subtotal − d, 2)` |

GST is rounded only as a whole (`ROUND(Σ, 2)`), never per line. The tax mode
is the shop's (`till_status.shop.tax_mode`).

```json
// p_lines: [{"qty":1,"unit_price":100,"gst_rate":18},{"qty":1,"unit_price":50,"gst_rate":5}], 10, 'EXCLUSIVE'
{ "tax_mode": "EXCLUSIVE", "subtotal": 150.00, "discount": 10, "taxable": 140.00,
  "gst": 19.13, "total": 159.13, "gst_after_discount": true,
  "lines": [ { "rate": 100, "value": 100, "discount_share": 6.67, "gst": 16.80 },
             { "rate": 50,  "value": 50,  "discount_share": 3.33, "gst": 2.33 } ] }
```

Error (raised): `TILL_BILL_INVALID` (no lines, quantity ≤ 0, negative price,
discount above the line, GST outside 0 to 100).

---

## 6. Sending a bill

### `till_process_sale(p_bill jsonb) -> jsonb`

```json
{ "p_bill": {
  "sale_id": "3f6c0b9e-6a0e-4f43-9f7e-2b1d1f0c7a11",
  "device_id": "9b2e…",
  "bill_no": "C1/26-27/194",
  "billed_at": "2026-12-12T10:41:07+05:30",
  "offline": true,
  "customer_id": null,
  "cashier_id": "e1d4…",
  "shift_id": "5a0c…",
  "location_id": null,
  "lines": [
    { "product_id": "PRD-123", "qty": "2", "unit_price": "62.00", "gst_rate": 5 },
    { "product_id": "PRD-456", "qty": "0.750", "unit_price": "120", "gst_rate": 0,
      "line_discount": "5", "name": "Loose dal", "hsn": "0713" }
  ],
  "bill_discount": "0",
  "payments": [ { "method": "CASH", "amount": "215.20" } ],
  "cash_tendered": "500",
  "client_total": "215.20",
  "tax_mode": "INCLUSIVE"
} }
```

| Field | Required | Notes |
|---|---|---|
| `sale_id` | yes | 8 to 64 of `A-Z a-z 0-9 - _`, first a letter or digit. THE idempotency key; never reuse |
| `device_id` | yes | This till, registered to this shop |
| `bill_no` | yes | In this till's series (`<prefix>/…`); year must match `billed_at`'s date in India |
| `tax_mode` | no, and NOT read by the server yet | EXCLUSIVE, INCLUSIVE or NONE: the GST way the bill was sold in. Today the server prices every bill in the way the shop has when the bill arrives, so a bill from before a change that arrives after it gets another total (`TOTAL_DIFFERS`), or is refused (`TILL_UNPAID_NEEDS_CUSTOMER`) |
| `billed_at` | yes | ISO 8601 with offset. The bill's own time |
| `offline` | no (false) | true when the bill was made with no server answer. Changes refusals into flags (below) |
| `customer_id` | if any amount is unpaid | A `clients.id` of this shop |
| `cashier_id` | no | A login of this shop: the bill is booked by them; otherwise by the signed-in login (the raw id is kept) |
| `shift_id` | no | The open shift; used by the shift's expected cash |
| `location_id` | no | Stock location; default the shop's first warehouse (as web) |
| `lines[]` | 1 to 500 | `product_id` (of this shop; a deleted product is fine), `qty` > 0 (fractions fine), `unit_price` as billed, `gst_rate` (default 0), `line_discount` rupees off the line (default 0), optional `name`, `hsn` (default from the product) |
| `bill_discount` | no | Rupees off the bill |
| `payments[]` | no | `{method, amount}`; method CASH, UPI, CARD, BANK, CHEQUE or CREDIT. Amounts as applied to the bill (not cash handed over) |
| `cash_tendered` | no | Cash handed over (change = tendered − cash due); stored on the bill |
| `client_total` | no | The till's own total, compared with the server's |

**A repeat is the same text.** The server compares a repeated bill with the
saved one by the md5 of the whole `p_bill`. So the till keeps what it sent until
the answer is there, and sends that text again, byte for byte, also when an update
in between would write more into it. New keys, those of today and any later one, go
only into a bill or a return that was never sent, or that the server has refused
(then nothing of it is booked, and it is written anew). For one that an older till
sent and did not keep, the text is written as that till wrote it, without the keys
`tax_mode`, `line_no`, `bill_no`, `refund_method`, `device_id` and `shift_id`
(the last two of a return).

What the server does:

1. Same `sale_id` already saved for this shop → `duplicate: true` with the
   stored figures, nothing changes. If the bill sent this time differs from
   the one saved, `payload_differs: true` and a `DUPLICATE_DIFFERS` flag
   keeps the new copy for the owner; it is NOT applied.
2. Works the total out with `till_bill_totals` from the line prices ON THE
   BILL (never today's price list). The till's own total is never trusted.
3. Books the payment: one method → that method. Several methods → the
   largest (CASH first on a tie), flagged `TENDER_BOOKED_DIFFERENTLY`; the
   exact split is kept on `till_sales.payments` and used for the shift. Any
   CREDIT tender with money still owed → a credit bill (as on web: the part
   paid now becomes a customer payment booked as CASH). No payments and a
   customer → credit bill. A bill of exactly 0.00 has no payments and is
   booked as paid (CASH, nothing in the cash book). Paid less than the total with no customer →
   refused `TILL_UNPAID_NEEDS_CUSTOMER`.
4. Posts through `process_sale`, the function web and phone use: stock per
   location, FIFO batch cost, cash book, GL, invoice. Tagged
   `source_app = 'TILL'` with the bill number.

For this bill (EXCLUSIVE shop): line 1 = 2 × 62 = 124, GST 5% = 6.20; line 2
rate = ROUND(120 − 5 / 0.75, 4) = 113.3333, value 0.75 × 113.3333 = 84.999975;
total = ROUND(208.999975 + 6.20, 2) = 215.20.

Answer (accepted):

```json
{ "ok": true, "duplicate": false, "sale_id": "3f6c…", "bill_no": "C1/26-27/194",
  "total": 215.20, "gst": 6.20, "discount": 0, "paid": 215.20, "status": "PAID",
  "payment_method": "CASH", "flags": ["STOCK_BELOW_ZERO"], "server_time": "…" }
```

Flags (the bill IS saved; the owner sees each one):

| Flag | When |
|---|---|
| `STOCK_BELOW_ZERO` | Sold more than the server's stock. Offline: always accepted. Online: accepted only if the shop does not stop sales below zero. Stock reads 0, not negative (process_sale keeps it at 0, unchanged); the shortfall is in the flag |
| `CREDIT_LIMIT_PASSED` | Offline bill took a customer past their credit limit |
| `TOTAL_DIFFERS` | `client_total` ≠ server total. The server's is booked |
| `TENDER_BOOKED_DIFFERENTLY` | Split tender, part-paid credit bill paid other than cash, or payments above the total |
| `SALE_TIME_NOT_KEPT` | `billed_at` more than 60 days old or 10 minutes ahead: booked on the bill's own date, but its time is the arrival time |

Answer (refused, kept for the owner):

```json
{ "ok": false, "refused": true, "sale_id": "3f6c…", "code": "NEGATIVE_STOCK_BLOCKED",
  "message": "NEGATIVE_STOCK_BLOCKED: Rice 5kg has 0.00 in stock and this bill needs 1.00",
  "exception_id": "…", "server_time": "…" }
```

Sending the same bill again after the owner fixes the cause is allowed; if it
is then accepted, its refusal closes itself.

Refusal codes:

| Code | Meaning |
|---|---|
| `TILL_BILL_INVALID` | A field is missing or malformed (the message names it) |
| `TILL_DEVICE_UNKNOWN` | `device_id` is not a till of this shop |
| `TILL_BILL_SERIES_MISMATCH` | `bill_no` is not in this till's series |
| `BILL_NO_INVALID` | Not `<prefix>/<yy-yy>/<n>` or longer than 16 |
| `BILL_NO_WRONG_YEAR` | The year in the number is not the year of `billed_at` in India |
| `BILL_NO_TAKEN` | The number is already on another bill of this shop |
| `BILL_NO_UNKNOWN_SERIES` | No device of this shop numbers that series |
| `TILL_SALE_ID_TAKEN` | The id belongs to another shop's bill |
| `TILL_CUSTOMER_UNKNOWN` | `customer_id` not in this shop (send the customer first) |
| `TILL_LOCATION_UNKNOWN` | `location_id` not a location of this shop |
| `TILL_PRODUCT_UNKNOWN` | A line names a product this shop does not have |
| `TILL_UNPAID_NEEDS_CUSTOMER` | Money owed on a bill with no customer |
| `NEGATIVE_STOCK_BLOCKED` | ONLINE bill, shop stops sales below zero |
| `CREDIT_LIMIT_EXCEEDED` | ONLINE bill past the customer's credit limit |
| `ACCESS_DENIED`, `SERVER_REFUSED` | Anything else; the message is the server's own words |

The bill is never half saved: a refusal undoes everything for that bill.

---

## 7. Void and return (decision 8)

### `till_void_sale(p_sale_id text, p_reason text default null) -> jsonb`

Void a bill the server already has (a bill still waiting on the PC is voided
there and sent as the bill followed by this call). Wraps `void_sale`: stock
and batches back, credit undone, invoice cancelled.

```json
{ "ok": true, "duplicate": false, "sale_id": "3f6c…", "bill_no": "C1/26-27/194",
  "voided_at": "…", "server_time": "…" }
```

Repeat → `duplicate: true`. Refused codes: `TILL_SALE_UNKNOWN` (send the
bill first), plus anything `void_sale` raises.

### `till_process_return(p_return jsonb) -> jsonb`

```json
{ "p_return": {
  "return_id": "8d1e…",
  "sale_id": "3f6c…",
  "returned_at": "2026-12-12T12:02:00+05:30",
  "reason": "damaged",
  "lines": [ { "product_id": "PRD-123", "qty": "1", "line_no": 1 } ],
  "client_total": "65.10",
  "bill_no": "C1/26-27/194",
  "refund_method": "CASH",
  "device_id": "5a90…",
  "shift_id": "b41c…",
  "tax_mode": "INCLUSIVE"
} }
```

`line_no` (the bill's line, from 1 in the order the till sent them), `bill_no`,
`refund_method` (CASH or CREDIT), `device_id` and `shift_id` (the till that pays
and its shift) and `tax_mode` (the way the bill was sold in, not the shop's of
today) are sent but NOT read by the server yet; a refused return is kept for the
owner as sent, with them.

Step 20270253 (held) reads `line_no`: the server takes the price, GST rate and
discount share of that line when it is a line of the product and its price and
rate have the units left, and otherwise the bill's lines in order. Its number is
the line's place in the list the till sent, from 1, until the bill is edited on
the web, which numbers the lines anew: a till that still has the old bill can then
name another line of the same product. The return is booked at that line's price
and flagged, never for more units than the product has left. So the till takes no
return on a bill that was edited there: with the question for earlier returns it also
reads the bill's `sale_items`, and when product, quantity and price are not, line by
line, those it sent, it pays nothing and says that the return is taken in the web app.

**Voided, or another amount.** With the same question the till reads the bill itself
(`sales`: `totalAmount`, `discount`, `voided_at`, `deleted_at`, `shopId`). It pays nothing when
the bill is voided or deleted there, or when its total or discount is not this PC's:
so an edit of only the discount, or of only the GST rate on a bill with GST on top,
is seen. A return changes neither figure on the server. `updated_at` is not used:
every return changes it. A bill whose total was booked differently from the start
(`TOTAL_DIFFERS`) is refused here for the same reason.
It also pays nothing when a bill made here without a customer has one there: the
server puts the refund on that customer's account, so cash from the drawer would be
the same money twice. The cashier takes that return in the web app. When the customer
is taken off the bill again, the till pays as before.
A bill made here WITH a customer that has another one there, or none (`shopId` empty or
WALKIN), is not returned here either: the credit would go to whom the server has. With
its own customer again it is returned as before. (Only the customer on the bill counts: a
customer deleted or renamed in the shop's list is not looked at.)
For every one of these reasons the return page takes nothing more: only Esc acts, and what
was typed is emptied. For the last two it names who the server has on the bill.
Each answer counts as it comes (the bill, its lines, what came back), also when another
one fails or is late. When one of them is missing, the question before the pay-out says
"Not checked with the server"; the return can still be paid, as before. Missing is also a
bill without any line and a return without its goods: a login that may not read a table
gets an empty list, not an error. (Of `sales_returns` itself that cannot be told: an empty
list there means that nothing came back.) A bill that is still waiting on this PC has no
such words: the server does not have it.
Without an answer, and once more when the pay-out key is pressed, the till goes by
its copy of the shop's bills.

What the till still cannot see:

- Offline: any void or edit that its copy has not brought yet. The till says that the
  bill was not checked, and pays when the cashier goes on; the
  server then refuses the return (`TILL_RETURN_ON_VOID`) or books its own figure and
  flags it. The same when the server does not answer within 3 seconds, and when the
  bill is voided between the answer and the pay-out.
- A bill made here WITH a customer that was given another one, or none, on the web, when
  the till has not heard of it (offline, or no answer in 3 seconds): the credit goes to
  whom the server has on the bill.
- An edit of only the GST rate on a bill with the GST in its prices, or with none:
  total and refund stay the same, only the GST in them is another.
- A bill that is not voided any more, was changed back, or whose customer was taken off
  again: the till refuses in the list until its copy has heard, also online, without
  asking the server. Nothing is paid wrongly; until then the return is taken in the web app.

Name, rate, GST rate and HSN come from the ORIGINAL bill's line. The refund is worked out by the server
(`process_sales_return`'s own rule for EXCLUSIVE/INCLUSIVE bills: the lines'
value less their share of the bill discount, plus GST; for NONE bills the
lines' value less their share of the bill discount). Wraps
`process_sales_return`: stock and cost back, customer credited or cash out.

```json
{ "ok": true, "duplicate": false, "return_id": "8d1e…", "sale_id": "3f6c…",
  "total_amount": 65.10, "server_time": "…" }
```

Repeat → `duplicate: true` (with `reversed` if the owner reversed it).
The till keeps the answer with the sent entry. When it gave over Rs 1 more than
`total_amount`, that entry says so in the sync centre under "Sent today", first in
the list, for five days. The till's own drawer and shift
figures stay what was given. The owner's list is the record, not this line.
Refused codes: `TILL_SALE_UNKNOWN`, `TILL_RETURN_ON_VOID`,
`TILL_RETURN_NOT_ON_BILL`, `TILL_RETURN_TOO_MANY` (more than sold less what
was already returned), `TILL_BILL_INVALID`, `TILL_SALE_ID_TAKEN`.
A differing `client_total` is flagged `TOTAL_DIFFERS` (accepted).

The refund is rounded once per return: the lines' values less their shares are
added up and rounded, and for an EXCLUSIVE bill their GST is added up and
rounded on its own. The till works it out the same way, so rounding raises NO
flag. Flags to expect are true ones (first three points below).

The till never gives back more than was paid for the bill, less what it gave
back on it before (`client_total` is what it gave). It knows only its own
returns, and those of others when it could ask (below).

A server with step 20270295 settles these roundings itself: the return that
brings back the last of a bill is booked with what is left of what was paid, if
that is within a rupee of its own figure. The till pays that return the same way,
once it knows that the server does. The sign is the column `sales.gst_mode`,
which comes with that step: the till asks for it together with what is back
already, and offline goes by the last answer. So on a server without the step
nothing changes, and until a till has asked once after it a last return can be
flagged for a paisa or two.

A return names its shift, so it waits (it is not sent) while the opening of that
shift is refused.

Known, not decided or not cured yet:

- One product on two lines of a bill at ONE price: the refund can differ by a paisa
  or two, because the till takes the share of the line that comes back and the server
  that of the product. Flagged.
- One product on a bill at two prices: the server takes the price, GST rate
  and discount share of the product's FIRST line, the till those of the line
  that comes back. Flagged when they differ. Cured by step 20270253 (`line_no`
  above), except after an edit of the bill on the web.
- A bill that is not marked `gst_after_discount`, with GST on top: the server gives
  back the lines' value without the GST (100 of 105 paid), before and after 20270253.
  The till's own bills are marked.
- Until 20270262 is live two stock movements of one second can get the same id
  (five random characters). The server then refuses a right bill or return as
  `SERVER_REFUSED`, "duplicate key value ... movement_log_pkey". Nothing is
  wrong with it: sent again from the list of refused entries, it is booked.
- The server uses the shop's GST mode of the day of the return, the till the
  bill's own. Flagged when they differ.
- Each return is rounded on its own, and a bill once for the whole. So a full
  return, or several that make one, can come to a paisa or a few more or less
  than was paid (0.01 on a bill of 0.00). The till stops at what was paid; the
  server books its own figure and flags it.
- A walk-in bill that is given a customer on the web after the sale (Sales >
  Edit), when the till has not heard of it (offline, or no answer in 3 seconds): the
  till pays cash and the server also credits the customer. No flag. A till that has
  heard of it pays nothing.
- One product on a bill at two prices or GST rates, and a return of it on the web:
  the till reads the price and GST rate of each returned line (`rate`, `tax_rate`)
  and takes it off the bill's line with that price (within half a paisa) and GST
  rate, as `sale_units_back` of 20270253 does. What fits no such line (another price
  or GST rate, or more units than were sold at it) is taken off in the order of
  `till_return_split`: the product's lines of one price and GST rate count as one, at
  the place of the first of them. So with one price on lines 1 and 3 and another on
  line 2, both lines 1 and 3 go before line 2. A server without 20270253 books a
  till's return at the product's first line, and flags it when the till paid another
  sum (`TOTAL_DIFFERS`).
- The till's OWN returns of such a product that were booked before 20270253: the
  server has them at the first line's price, the till on the line that came back. So
  a later return of the same bill can still differ after the step is live, by the
  difference of the two prices. Flagged.
- A till that is online reads `sales_returns` and `sales_return_items` of the
  bill before it pays (it waits 3 seconds at most). Without an answer, or when
  two tills pay at the same moment, cash can go out for goods that are back
  already: the return is refused later (`TILL_RETURN_TOO_MANY`) and is on the
  owner's list with the bill, the till's refund and how it was paid.

**Held change (20270291, not applied).** Three optional fields:

- `refund_method`: `CASH`, `UPI`, `CARD` or `CREDIT`. A walk-in is paid back
  from that account (`CARD` from the bank account; `CREDIT` is refused). A named
  customer with CASH, UPI or CARD is credited and paid back at once, at most the
  credit held then: more is refused with `REFUND_OVER_CREDIT`, and the return
  with it. With `CREDIT` no money moves.
- `shift_id`: the open shift. What was paid back comes off what the shift should
  hold, by method.
- `device_id`: the till. Send it with every `shift_id`. The return counts in the
  shift only when the shift is of this shop and of this till. If not, the return is
  booked all the same, counts in no shift and is flagged `SHIFT_NOT_COUNTED`
  (`detail.reason`: `OTHER_TILL`, `UNKNOWN`, or `NO_DEVICE` when `device_id` is
  missing). So the shift's open must have been accepted before its first return.

None sent: as today. A login that may not pay money back is refused for a
named customer (`REFUND_NOT_ALLOWED`), as on the web. The server can be switched
to accept and flag it instead (`_till_refund_without_right`).

A repeat is compared with the first copy, as for bills: `payload_differs: true` and
the flag `DUPLICATE_DIFFERS` when they are not the same (send the very same body
again). Nothing is booked twice, and the second copy changes nothing. When two tills
return the same goods at once, the second gets `TILL_RETURN_TOO_MANY`.

With 20270253 a return above what the bill has left is cut. A named customer sent with
CASH, UPI or CARD is then paid back in the books what was booked, and the shift gives
that much; what the till paid above it is on the owner's list only.
The one refusal for the money left is the one above: a named customer who holds no credit,
because the bill is still owed, sent with CASH, UPI or CARD. `REFUND_OVER_CREDIT` refuses
the return whole: no goods back, nothing booked, and it waits on the owner's list, although
the till has paid. Sent with CREDIT it is booked.

Known, not changed by it:

- A return booked after its shift was closed is not in the stored close until the
  close is sent again.
- UPI or card paid back above what the shift took by that method makes the server
  expect a figure below 0. A close cannot send one (`counted` and `expected` are 0 or
  more), so the difference is flagged `SHIFT_DIFFERENCE`.

---

## 8. Shifts

### `till_shift_open(p_shift jsonb) -> jsonb`

```json
{ "p_shift": { "shift_id": "5a0c…", "device_id": "9b2e…", "opened_at": "2026-12-12T09:00:00+05:30",
               "opening_cash": "1000", "cashier_id": "e1d4…" } }
```
→ `{ "ok": true, "duplicate": false, "shift_id": "…", "opened_at": "…", "opening_cash": 1000 }`.
Refused: `TILL_DEVICE_UNKNOWN`, `TILL_BILL_INVALID`, `TILL_SALE_ID_TAKEN`.

### `till_shift_close(p_shift jsonb) -> jsonb`

```json
{ "p_shift": { "shift_id": "5a0c…", "closed_at": "2026-12-12T21:00:00+05:30",
               "counted":  { "CASH": "1160", "UPI": "50" },
               "expected": { "CASH": "1160", "UPI": "50" },
               "bills_on_till": 3, "note": "" } }
```

`counted` and `expected` are `{method: amount}` (CASH, UPI, CARD, BANK,
CHEQUE). The server works out its own expected figure from the bills it has
for the shift: `CASH = opening_cash + cash payments`, other methods their
payments, voided bills left out, CREDIT never counted.

```json
{ "ok": true, "duplicate": false, "shift_id": "…",
  "counted": { "CASH": 1160, "UPI": 50 }, "expected_client": { … },
  "expected_server": { "CASH": 1140, "UPI": 50 }, "difference": { "CASH": 20, "UPI": 0 },
  "bills_on_till": 3, "bills_on_server": 2, "provisional": true, "server_time": "…" }
```

`provisional: true` while the server has fewer of the shift's bills than
the till. Send the same close again once the waiting list is empty: the
count first sent stands, the server's figures are worked out again, and it
turns final (`duplicate: true`). A non-zero difference is flagged
`SHIFT_DIFFERENCE` for the owner (it settles itself if a later close
matches). Drawer counts write no money anywhere. Refused:
`TILL_SHIFT_UNKNOWN` (send the open first), `TILL_BILL_INVALID`.

Cash refunds from returns are not yet tied to a shift (returns carry no
`shift_id`); the till shows them in its own close. 20270291 (held) changes this.

---

## 9. Spare copy of the till's database key (decision 7, option A)

The till does NOT call RPCs for its key. It calls the `till-key` edge
function, which wraps the key with a server secret the database never holds
(AES-256-GCM; see `docs/till-key-escrow.md`). The database only ever stores
and returns the function's envelope, so the RPCs below are useless for
reading or planting a key directly.

```
POST {SUPABASE_URL}/functions/v1/till-key
apikey: <anon key>
Authorization: Bearer <access token of the signed-in login>
Content-Type: application/json
```

Every response carries `Cache-Control: no-store`; do not cache or log the
body of a `fetch` answer.

### deposit (any login of the shop, for a till registered to the shop)

```json
{ "action": "deposit", "device_id": "<till uuid>", "key": "<base64 of the raw key, 16 to 256 bytes>" }
```

→ `200 { "ok": true, "duplicate": false, "version": 1, "kid": "<wrap key id>" }`
or `200 { "ok": true, "duplicate": true, "version": 1 }` (this key is
already held). Keys are only added: a different key → a new `version`.
Deposit again on every start (cheap when duplicate): after the server's wrap
key is rotated, that next deposit stores the same key as a new version under
the new wrap key.

### fetch (shop OWNER only)

```json
{ "action": "fetch", "device_id": "<till uuid>" }
```

Only within 10 minutes of signing in (or with a second factor), at most 5
successful fetches per shop per hour. →
`200 { "ok": true, "device_id": "…", "usable": 2, "keys": [ { "version": 2, "key": "<base64>", "kid": "…", "deposited_at": "…", "rewrap_due": false }, { "version": 1, "kid": "…", "deposited_at": "…", "error": "TILL_KEY_UNWRAP_FAILED" } ] }`
(newest first; try each `key`; an entry with `error` has no key).

### revoke (OWNER)

```json
{ "action": "revoke", "device_id": "<till uuid>", "version": 2 }
```

`version` optional (all live versions). → `200 { "ok": true }`.

### Error codes (body `{ "ok": false, "code": "…", "reason"?: "…" }`)

| HTTP | code | meaning |
|---|---|---|
| 400 | `TILL_KEY_BAD_REQUEST` | not JSON, unknown action, device_id not a uuid, bad version |
| 400 | `TILL_KEY_BAD_KEY` | `key` not base64 or not 16 to 256 bytes |
| 401 | `TILL_KEY_UNAUTHENTICATED` / `TILL_KEY_NOT_SIGNED_IN` | no or dead session |
| 403 | `TILL_KEY_NOT_OWNER` | fetch/revoke by a login that is not the owner |
| 403 | `TILL_KEY_REAUTH_REQUIRED` | owner must sign in again (or use the second factor) |
| 404 | `TILL_KEY_DEVICE_UNKNOWN` | till not registered to this shop |
| 404 | `TILL_KEY_NOT_FOUND` | no live key for this till |
| 405 | `TILL_KEY_METHOD` | not POST |
| 409 | `TILL_KEY_VERSION_CONFLICT` | three deposits raced; send again |
| 429 | `TILL_KEY_RATE_LIMITED` | 5 fetches this hour already |
| 502 | `TILL_KEY_SERVER_ERROR` | database call failed; retry later |
| 503 | `TILL_KEY_WRAP_KEY_MISSING` / `TILL_KEY_WRAP_KEY_PREVIOUS_INVALID` | server secret not set or malformed; nothing was stored |

Retry 5xx and 409 later with the same body; 4xx other than 409/429 are final.

### The RPCs behind it (called only by the function, with the caller's JWT)

- `till_key_deposit(p_device_id uuid, p_key_fp text, p_version integer default null, p_wrapped_key text default null) -> jsonb`:
  step 1 (no envelope) → `duplicate` or `{ready, tenant_id, next_version}`;
  step 2 stores a `tkw1.` envelope as exactly that version
  (`version_conflict` otherwise). Anything that is not an envelope →
  `not_wrapped`. Also `device_unknown`, `invalid`, `not_signed_in`.
- `till_key_fetch(p_device_id uuid) -> jsonb`: envelopes only, with
  `tenant_id` for the binding; refusals `not_owner`, `reauth_required`,
  `rate_limited`, `not_found`.
- `till_key_revoke(p_device_id uuid, p_version integer default null) -> jsonb` (owner).
### `till_key_log_list() -> jsonb` (owner): the last 500 deposits, fetches and revokes.

---

## 10. What the owner's web and phone will call (screens not built)

### `till_exceptions_list(p_status text default 'OPEN', p_limit integer default 200) -> jsonb`

Owner, or a custom login allowed to edit sales. `p_status` OPEN, RESOLVED or
ALL.

```json
{ "open_count": 3, "refused_open": 1,
  "items": [ { "id": "…", "op": "SALE", "ref_id": "3f6c…", "sale_id": "3f6c…",
               "device_id": "…", "bill_no": "C1/26-27/194", "kind": "REFUSED",
               "code": "BILL_NO_TAKEN", "message": "…", "detail": { … },
               "payload": { …the bill as sent… }, "status": "OPEN", "attempts": 2,
               "first_at": "…", "last_at": "…" } ] }
```

### `till_exception_resolve(p_id uuid, p_note text default null) -> jsonb`

Marks one row resolved ("Set aside" for a refusal). Idempotent.

Rows are also readable directly (`till_bill_exceptions`, RLS: same people);
`till_sales` and `till_shift_sessions` are readable by every login of the
shop. None of the three is writable by any app login.

---

## 11. Pulling products, prices, customers and stock

Nothing new is needed for these; the till uses what the phone uses.

1. `phone_sync_probe(p_tenant_id uuid, p_since jsonb)` (exists): for each
   table name in `p_since` (`{"products": "<last max updated_at>", …}`) it
   answers `{c: rows changed since (up to 1000), m: newest updated_at}` and,
   for `business_profile, client_payments, day_book, inventory_balances,
   product_batches, purchase_returns, route_stops, users`, the ids deleted
   since (`d`). Covers `products, clients, inventory_balances,
   inventory_locations, business_profile, users, invoices, sales` and more.
   Also returns `now` and `restored_at` (a shop restore: re-read everything).
2. For each table with `c > 0`, read the changed rows:
   `GET /rest/v1/products?tenant_id=eq.<t>&updated_at=gt.<since>&order=updated_at.asc&limit=1000`.
3. Tables the probe does not list, read the same way by `updated_at`:
   `price_lists`, `party_price_lists`, `item_units`, `product_categories`.
   `product_aliases` (barcode aliases) has no `updated_at`: re-read it whole
   (it is small) on each refresh.
4. Plan and offline allowance: `till_status` (section 4).
5. A column the till keeps before every server has it (`sales.gst_mode`, 20270295):
   the till asks for it alone once a round (`GET /rest/v1/sales?select=gst_mode&limit=1`)
   and leaves it out of every other read until the answer is a list of rows with it (an
   empty list too). Any other answer, or none within 5 seconds, is "not yet" and does not
   keep the round from going on. Once it is there, all bills of the kept years are read
   again once. If the bills are then refused because of the column, the till reads them
   without it and asks for it again a day later. A migration that adds such a column
   does not have to touch `updated_at`.

Stock on the till = the server's `inventory_balances` for the till's
location, minus what this till sold since. Deleted products are soft
deleted (`deleted_at`) and still sell.

---

## 12. Not in this contract yet

- Split tender booked across methods in the cash book (today: largest
  method, flagged; the split is kept on `till_sales.payments`).
- Cess on till lines (the web does not add cess to the total either).
- Supervisor PIN verifiers, drawer no-sale opens, and a printed shift report.
- Cash refunds from returns tied to a shift (20270291, held).
- A list of missing bill numbers per till (the server keeps the highest
  number per series; a gap list is a small follow-up on `till_sales`).
