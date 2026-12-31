// The A4 invoice in the four designs of the web (invoiceModels.jsx / invoiceModels.css).
// Sizes are the web's CSS pixels: 794 of them are 210 mm.
#let d = json("/d.json")
#let px = 210mm / 794
#let ink = rgb("#111418")
#let soft = rgb("#2E343B")
#let grey = rgb("#4b5158")
#let hair = rgb("#E3E3E1")
#let paper = rgb("#F1F1F1")
#let acc = rgb(d.accent)
#let noto = ("Noto Sans Malayalam", "Noto Sans Devanagari")
#let tight = ("Inter Tight",) + noto
#let figures = ("Inter Tight Tnum", "Inter Tight") + noto

#let pads = (
  model-classic: (x: 40, top: 36, bottom: 30),
  model-modern: (x: 48, top: 44, bottom: 36),
  model-bold: (x: 48, top: 40, bottom: 32),
  model-compact: (x: 34, top: 30, bottom: 26),
).at(d.model)
#set page(
  width: 210mm, height: 297mm,
  margin: (x: pads.x * px, top: pads.top * px, bottom: (pads.bottom + 12) * px),
  footer-descent: 0pt,
  footer: context if counter(page).final().first() > 1 {
    set text(size: 8.5 * px, fill: grey)
    grid(columns: (1fr, auto), d.number, [Page #counter(page).display() of #counter(page).final().first()])
  },
)
#set document(title: d.title + " " + d.file_title, author: d.file_author)
#set text(font: ("Inter",) + noto, size: 10.5 * px, fill: ink, lang: "en", hyphenate: false, top-edge: 0.95em, bottom-edge: -0.25em)
#set par(leading: 0.2em, spacing: 0.2em)
#set table.cell(breakable: false)

#let some(s) = s != ""
// Smaller if it is wider than its place: very large figures. `free` = the same without a width.
#let fit(free, body) = layout(place => {
  let wide = measure(free).width
  if wide > place.width { scale(place.width / wide * 100%, reflow: true, origin: top + left, free) } else { body }
})
#let nmb(s, weight: 500, ..a) = text(font: figures, weight: weight, ..a, s)
#let strong-ink = state("strong", ink)
#let bold(s) = context text(weight: 600, fill: strong-ink.get(), s)
#let lb(s) = block(above: 0pt, below: 4 * px, text(font: tight, size: 8.5 * px, weight: 600, tracking: 0.09em, fill: grey, upper(s)))
#let nm(s) = block(above: 0pt, below: 4 * px, text(font: tight, size: 12 * px, weight: 600, fill: ink, s))
#let h4(s, size: 15, fill: ink) = block(above: 0pt, below: 4 * px, text(font: tight, size: size * px, weight: 600, fill: fill, s))
#let lines(..a) = a.pos().filter(x => x != none).join(linebreak())
#let dots(..a) = a.pos().filter(x => x != none).join([ · ])
#let logo(side, fill: none) = if d.logo { box(width: side * px, height: side * px, fill: fill, inset: if fill == none { 0pt } else { 3 * px }, radius: 8 * px, clip: true, image("/logo", width: 100%, height: 100%, fit: "contain")) }

#let gstin(g) = if some(g) [GSTIN #bold(g)]
#let shop-tax = dots(gstin(d.shop.gstin), if some(d.shop.state) [State #d.shop.state])
#let shop-contact = (d.shop.phone, d.shop.email).filter(some).join(" · ")
#let buyer-tax = dots(gstin(d.buyer.gstin), if some(d.buyer.state) [State #d.buyer.state])
#let text-or(s, other: none) = if some(s) { s } else { other }
#let no-label = if d.bill [Bill no.] else [Invoice no.]
#let date-label = if d.bill [Bill date] else [Invoice date]

#let declaration = if some(d.declaration) {
  block(width: 100%, above: 12 * px, below: 12 * px, stroke: 1 * px + ink, radius: 4 * px, inset: (x: 10 * px, y: 6 * px), align(center, text(font: tight, size: 9.5 * px, weight: 600, d.declaration)))
}
#let custom = d.custom.map(((l, v)) => box[#l: #bold(v)]).join(h(14 * px))

// ---- the items
#let items(size: 10.5, y: 8, x: 6, head: (:), ruled: none, bands: false, inline: false, ix: 24, last: 0) = {
  let cols = (
    (w: ix * px, a: center, h: "#"),
    (w: 1fr, a: left, h: "Description"),
    if d.hsn { (w: if d.wide_hsn { 80 * px } else { auto }, a: left, h: "HSN/SAC") },
    (w: auto, a: right, h: "Qty"),
    if d.unit { (w: if d.wide_unit { 80 * px } else { auto }, a: left, h: "Unit") },
    (w: auto, a: right, h: "Rate"),
    if d.discount { (w: auto, a: right, h: "Discount") },
    ..if d.tax { ((w: auto, a: right, h: "Taxable value"), (w: auto, a: right, h: "GST")) } else { ((w: auto, a: right, h: "Amount"),) },
  ).filter(c => c != none)
  let n = d.lines.len()
  let edge = ruled == none
  table(
    columns: cols.map(c => c.w),
    align: cols.map(c => c.a + top),
    inset: (c, r) => (
      left: if edge and c == 0 and not bands { 0pt } else { x * px }, right: if edge and c == cols.len() - 1 and not bands { 0pt } else { x * px },
      top: if r == 0 { head.top * px } else { y * px },
      bottom: if r == 0 { head.bottom * px } else if r == n { (y + last) * px } else { y * px }),
    fill: (_, r) => if r == 0 { head.at("fill", default: none) } else if bands and calc.even(r) { rgb("#F7F7F6") },
    stroke: (c, r) => (
      left: if not edge and c > 0 { ruled },
      top: if not edge and r == 0 { ruled },
      bottom: if r == 0 { head.at("rule", default: none) } else if r == n { if edge { none } else { ruled } } else { 1 * px + if edge { hair } else { rgb("#C9CCD0") } }),
    table.header(..cols.map(c => text(font: tight, size: 8.5 * px, weight: 600, tracking: 0.05em, fill: head.at("ink", default: grey), upper(c.h)))),
    ..d.lines.enumerate().map(((i, l)) => {
      let row = if l.long { c => table.cell(breakable: true, c) } else { c => c }
      let small(s) = text(size: (size - 1) * px, fill: grey, s)
      (
        text(size: size * px, fill: grey, str(i + 1)),
        text(size: size * px, bold(l.name) + if some(l.note) { if inline { h(6 * px) } else { linebreak() } + small(l.note) }),
        if d.hsn { text(size: size * px, l.hsn) },
        nmb(size: size * px, l.qty),
        if d.unit { text(size: size * px, l.unit) },
        nmb(size: size * px, l.rate),
        if d.discount {
          nmb(size: size * px, if some(l.discount) { l.discount + if some(l.pct) { if inline { h(6 * px) } else { linebreak() } + small(l.pct) } } else if some(l.pct) { l.pct } else { "–" })
        },
        ..if d.tax { (nmb(size: size * px, l.taxable), nmb(size: size * px, l.tax)) } else { (nmb(size: size * px, l.total),) },
      ).filter(c => c != none).map(row)
    }).flatten(),
  )
}

// ---- tax by rate
#let tax-table = if d.table != "off" {
  let head(s) = text(font: tight, size: 8.5 * px, weight: 600, tracking: 0.04em, fill: grey, upper(s))
  let cell(s, w: 500) = nmb(size: 9.5 * px, weight: w, s)
  let n = d.rates.len()
  let of(first) = table(
    columns: (first,) + (auto,) * (d.heads.len() + 2),
    align: (c, _) => if c == 0 { left } else { right },
    inset: (c, _) => (left: if c == 0 { 0pt } else { 6 * px }, right: if c == d.heads.len() + 2 { 0pt } else { 6 * px }, y: 4 * px),
    stroke: (_, r) => (bottom: if r == 0 or r == n { 1 * px + ink } else if r < n { 1 * px + hair }),
    table.header(head("GST rate"), head("Taxable value"), ..d.heads.map(head), head("Total tax")),
    ..d.rates.map(r => (cell(r.pct), cell(r.taxable), ..r.tax.map(cell), cell(r.total))).flatten(),
    cell("Total", w: 600), cell(d.taxes.taxable, w: 600), ..d.taxes.tax.map(cell.with(w: 600)), cell(d.taxes.total, w: 600),
  )
  block(above: 0pt, below: 10 * px, fit(of(auto), of(1fr)))
}

// ---- the totals
#let totals(size: 10.5, big: 13, due-size: 13, boxed: false, due-fill: none, bleed: 0) = {
  let row(l, v, fill: soft) = grid(columns: (1fr, auto), inset: (y: 3.5 * px), text(size: size * px, fill: fill, l), nmb(size: size * px, fill: ink, v))
  let strong(l, v, s, w, ink) = grid(columns: (1fr, auto), text(font: tight, size: s * px, weight: w, fill: ink, l), nmb(size: s * px, weight: 600, fill: ink, v))
  set block(spacing: 0pt)
  for r in d.rows { row(..r) }
  if boxed { block(width: 100%, above: 6 * px, below: 2 * px, fill: acc, radius: 4 * px, inset: (x: 10 * px, y: 8 * px), strong("Total", d.total, big, 600, white)) } else {
    block(width: 100%, above: 5 * px, stroke: (top: 1.5 * px + ink), inset: (top: 8 * px, bottom: 4 * px), strong("Total", d.total, big, 600, ink))
  }
  if some(d.paid) {
    row("Amount paid", d.paid)
    pad(x: -bleed * px, block(width: 100%, above: 4 * px, fill: due-fill, stroke: (top: if due-size > 13 { 1.5 * px + acc } else { 1 * px + ink }), inset: (x: bleed * px, top: 7 * px, bottom: 6 * px), strong("Balance due", d.balance, due-size, 700, ink)))
  }
  if d.previous != none {
    block(width: 100%, above: 4 * px, stroke: (top: (paint: rgb("#B7BCC2"), thickness: 1 * px, dash: "dashed")), inset: (top: 4 * px), row("Previous balance", d.previous.at(0)))
    row("Current balance", d.previous.at(1))
  }
}

#let in-words(label: "Amount in words", inline: false, size: 10) = if some(d.words) {
  if inline { block(above: 0pt, below: 7 * px, text(font: tight, size: 8.5 * px, weight: 600, tracking: 0.09em, fill: grey, upper(label)) + h(6 * px) + text(size: size * px, weight: 500, d.words)) } else {
    block(above: 0pt, below: 10 * px, lb(label) + text(size: size * px, weight: 500, d.words))
  }
}
#let bank = some(d.shop.upi) or some(d.shop.bank)
#let pay-to(side: 58) = if d.qr or bank {
  block(above: 0pt, below: 8 * px, breakable: false, grid(columns: 2, column-gutter: 10 * px, align: horizon,
    if d.qr { align(center, image("/qr", width: side * px) + v(3 * px, weak: true) + text(size: 8 * px, fill: grey)[Scan #d.balance]) },
    if bank {
      set text(size: 9.5 * px, fill: soft)
      lb("Pay to")
      lines(if some(d.shop.upi) [UPI #bold(d.shop.upi)], if some(d.shop.bank) { d.shop.bank })
    }))
}
#let terms = if d.terms.len() > 0 {
  set text(size: 9 * px, fill: soft)
  lb("Terms")
  enum(indent: 0pt, body-indent: 4 * px, spacing: 0.2em, ..d.terms)
}
#let sign(width: 150, height: 44) = if d.sign {
  set text(size: 9.5 * px, fill: soft)
  align(right, block(breakable: false)[
    For #d.shop.name \
    #if d.signature { image("/signature", height: height * px, width: 160 * px, fit: "contain") } else { v(height * px) ; line(length: width * px, stroke: 1 * px + ink) ; v(4 * px, weak: true) }
    #text(font: tight, size: 10 * px, weight: 600, fill: ink, d.sign_label)
  ])
}
#let foot = if some(d.footer) { v(1fr) ; block(above: 14 * px, width: 100%, align(center, text(size: 8.5 * px, fill: rgb("#6E737A"), d.footer))) }
#let bill-to(tail) = {
  lb("Bill to")
  nm(d.buyer.name)
  lines(text-or(d.buyer.address), text-or(d.buyer.phone), tail)
}

// ---- A, classic grid
#let classic() = {
  let rule = 1 * px + ink
  let cell(body) = block(width: 100%, inset: (x: 12 * px, y: 10 * px), { set text(size: 10 * px, fill: soft); body })
  let two(..a) = block(width: 100%, breakable: false, spacing: 0pt, stroke: (bottom: rule), grid(columns: (1fr, 1fr), stroke: (c, _) => (left: if c > 0 { rule }), ..a.pos().map(cell)))
  let kv(k, v) = block(spacing: 0pt, text(font: tight, size: 8.5 * px, weight: 600, tracking: 0.07em, fill: grey, upper(k)) + linebreak() + text(font: tight, size: 10.5 * px, weight: 600, fill: ink, v))
  block(width: 100%, stroke: 1.2 * px + ink, {
    set block(spacing: 0pt)
    block(width: 100%, fill: paper, stroke: (bottom: 1.2 * px + ink), inset: (x: 10 * px, y: 8 * px), {
      place(right + horizon, text(size: 9 * px, style: "italic", fill: soft)[Original for recipient])
      align(center, text(font: tight, size: 13 * px, weight: 700, tracking: 0.14em, upper(d.title)))
    })
    if some(d.declaration) { block(width: 100%, stroke: (bottom: rule), inset: 6 * px, align(center, text(font: tight, size: 9.5 * px, weight: 600, d.declaration))) }
    two(
      grid(columns: if d.logo { (auto, 1fr) } else { (1fr,) }, column-gutter: 12 * px, ..if d.logo { (logo(44),) },
        h4(d.shop.name) + lines(text-or(d.shop.address), text-or(shop-contact), shop-tax)),
      grid(columns: (1fr, 1fr), gutter: (12 * px, 9 * px), ..(
        kv(no-label, d.number), kv(date-label, d.date),
        if some(d.due) { kv("Due date", d.due) },
        if some(d.place) { kv("Place of supply", d.place) },
        if d.tax { kv("Reverse charge", d.reverse) },
        if some(d.eway) { kv("e-Way bill", d.eway) },
      ).filter(x => x != none)))
    two(bill-to(buyer-tax), { lb("Ship to"); nm(d.buyer.name); lines(text-or(d.buyer.ship), if some(d.vehicle) [Vehicle #d.vehicle]) })
    if custom != none { block(width: 100%, stroke: (bottom: rule), cell(custom)) }
    items(size: 10, y: 6, ruled: rule, head: (top: 7, bottom: 7, fill: paper, rule: rule, ink: ink), last: 34)
    two({ if d.table != "off" { lb("Tax summary") } ; tax-table; in-words(); pay-to() }, totals(due-fill: paper, bleed: 12))
    block(width: 100%, breakable: d.long_terms, grid(columns: (1fr, 1fr), stroke: (c, _) => (left: if c > 0 { rule }), cell(terms), cell(sign())))
  })
  foot
}

#let brand(size: 44, name: 15, fill: soft, ink: ink, back: none) = grid(columns: if d.logo { (auto, 1fr) } else { (1fr,) }, column-gutter: 12 * px, ..if d.logo { (logo(size, fill: back),) }, {
  h4(d.shop.name, size: name, fill: ink)
  set text(size: 9.5 * px, fill: fill)
  strong-ink.update(ink)
  lines(text-or(d.shop.address), text-or(shop-contact), shop-tax)
  strong-ink.update(rgb("#111418"))
})
#let caps(s, fill: grey) = text(size: 9 * px, weight: 600, tracking: 0.04em, fill: fill, upper(s))
#let lower(..a) = block(width: 100%, breakable: false, above: 16 * px, grid(columns: (1fr, 250 * px), column-gutter: 40 * px, { if d.table == "below" { tax-table } ; in-words() ; a.pos().at(1, default: none) }, { if d.table == "beside" { tax-table } ; a.pos().at(0) }))

// ---- B, modern minimal
#let modern() = {
  grid(columns: (1fr, auto), column-gutter: 24 * px, brand(), align(right, text(font: tight, size: 26 * px, weight: 600, tracking: -0.02em, fill: acc, d.title) + v(2 * px) + caps("Original for recipient")))
  declaration
  let kv(k, v) = lb(k) + v
  let val(s) = text(font: tight, size: 13 * px, weight: 600, s)
  block(width: 100%, above: 24 * px, below: 18 * px, stroke: (top: 1.5 * px + acc, bottom: 1 * px + hair), inset: (y: 14 * px), grid(columns: (1.5fr, 1fr, 1fr, 1fr), column-gutter: 16 * px,
    lb("Balance due") + { let b = nmb(size: 26 * px, weight: 600, d.balance); fit(b, b) }, kv("Due date", val(text-or(d.due, other: "—"))), kv(no-label, val(d.number)), kv(date-label, val(d.date))))
  {
    set text(size: 10 * px, fill: soft)
    grid(columns: (1.5fr, 1fr, 1fr), column-gutter: 16 * px,
      bill-to(gstin(d.buyer.gstin)),
      { lb("Place of supply"); nm(text-or(d.place, other: "—")); if d.tax [Reverse charge: #d.reverse] },
      if some(d.eway) or some(d.vehicle) { lb("Transport"); if some(d.eway) { nm("e-Way " + d.eway) }; if some(d.vehicle) [Vehicle #d.vehicle] })
  }
  v(14 * px)
  if custom != none { block(below: 12 * px, text(size: 9.5 * px, fill: soft, custom)) }
  items(ix: 20, head: (top: 0, bottom: 8, rule: 1.5 * px + ink))
  lower(totals(due-size: 15))
  if d.qr or bank or d.terms.len() > 0 or d.sign {
    block(width: 100%, breakable: d.long_terms, above: 24 * px, stroke: (top: 1 * px + hair), inset: (top: 16 * px), grid(columns: (1.1fr, 1.2fr, .9fr), column-gutter: 20 * px, align: (bottom, top, bottom), pay-to(), terms, sign()))
  }
  foot
}

// ---- C, bold header
#let bold-header() = {
  let faint = rgb(255, 255, 255, 235)
  let side = pads.x * px
  pad(x: -side, top: -pads.top * px, block(width: 100%, fill: acc, inset: (x: side, top: 34 * px, bottom: 28 * px), below: 0pt, grid(columns: (1fr, auto), column-gutter: 24 * px,
    brand(name: 17, fill: faint, ink: white, back: white),
    align(right, {
      set text(fill: white)
      text(font: tight, size: 22 * px, weight: 700, tracking: 0.1em, upper(d.title))
      linebreak()
      text(font: tight, size: 11 * px, weight: 600)[#d.number · #d.date]
      linebreak()
      caps("Original for recipient", fill: faint)
    }))))
  declaration
  let card(body) = block(width: 100%, stroke: (left: 4 * px + acc, rest: 1 * px + rgb("#D9DBDE")), radius: 6 * px, inset: (x: 12 * px, y: 11 * px), { set text(size: 10 * px, fill: soft); body })
  let kv(k, v) = text(font: tight, size: 8.5 * px, weight: 600, tracking: 0.07em, fill: grey, upper(k)) + linebreak() + text(font: tight, size: 10.5 * px, weight: 600, fill: ink, v)
  block(width: 100%, above: 22 * px, below: 20 * px, grid(columns: (1.2fr, 1fr), column-gutter: 14 * px,
    card(bill-to(buyer-tax)),
    card(grid(columns: (1fr, 1fr), gutter: (12 * px, 9 * px), ..(
      kv("Due date", text-or(d.due, other: "—")), kv("Place of supply", text-or(d.place, other: "—")),
      if d.tax { kv("Reverse charge", d.reverse) }, if some(d.eway) { kv("e-Way bill", d.eway) }, if some(d.vehicle) { kv("Vehicle", d.vehicle) },
    ).filter(x => x != none)))))
  if custom != none { block(below: 12 * px, text(size: 9.5 * px, fill: soft, custom)) }
  items(bands: true, head: (top: 8, bottom: 8, fill: acc, ink: white))
  lower(totals(boxed: true), pay-to())
  if d.terms.len() > 0 or d.sign {
    block(width: 100%, breakable: d.long_terms, above: 24 * px, stroke: (top: 1 * px + hair), inset: (top: 14 * px), grid(columns: (1.4fr, 1fr), column-gutter: 24 * px, align: bottom, terms, sign()))
  }
  foot
}

// ---- D, compact
#let compact() = {
  let pair(k, v) = box(text(fill: grey, k) + [ ] + bold(v))
  let strip(body) = block(width: 100%, spacing: 0pt, stroke: (bottom: 1 * px + rgb("#C9CCD0")), inset: (y: 7 * px), { set text(size: 9 * px); body })
  block(width: 100%, below: 0pt, stroke: (bottom: 1.5 * px + acc), inset: (bottom: 8 * px), grid(columns: (1fr, auto), column-gutter: 16 * px,
    grid(columns: if d.logo { (auto, 1fr) } else { (1fr,) }, column-gutter: 10 * px, ..if d.logo { (logo(34),) }, {
      h4(d.shop.name, size: 13)
      set text(size: 9 * px, fill: soft)
      lines(dots(text-or(d.shop.address), text-or(d.shop.phone)), shop-tax)
    }),
    text(size: 9 * px, fill: soft, text(font: tight, size: 12 * px, weight: 700, tracking: 0.1em, fill: ink, upper(d.title)) + [ · Original for recipient])))
  declaration
  strip((
    pair("No.", d.number), pair("Date", d.date),
    if some(d.due) { pair("Due", d.due) }, if some(d.place) { pair("Place of supply", d.place) }, if d.tax { pair("Reverse charge", d.reverse) },
    if some(d.eway) { pair("e-Way", d.eway) }, if some(d.vehicle) { pair("Vehicle", d.vehicle) },
  ).filter(x => x != none).join(h(16 * px)))
  strip(dots(text(fill: grey)[Bill to] + [ ] + bold(d.buyer.name) + if some(d.buyer.address) [, #d.buyer.address], buyer-tax))
  if custom != none { block(above: 5 * px, below: 0pt, text(size: 9.5 * px, fill: soft, custom)) }
  v(4 * px, weak: true)
  items(size: 9.5, y: 4.5, x: 4, ix: 18, inline: true, head: (top: 6, bottom: 6, rule: 1 * px + ink))
  block(width: 100%, breakable: d.long_terms, above: 8 * px, stroke: (top: 1 * px + ink), inset: (top: 7 * px), grid(columns: (1fr, 230 * px), column-gutter: 24 * px, {
    set text(size: 9 * px, fill: soft)
    if d.table != "off" {
      block(below: 7 * px, text(font: tight, size: 8.5 * px, weight: 600, tracking: 0.09em, fill: grey, upper("Tax by rate")) + h(6 * px)
        + d.rates.map(r => r.pct + ": taxable " + r.taxable + d.heads.zip(r.tax).map(((h, t)) => ", " + h + " " + t).join()).join(" · ") + " · total tax " + d.taxes.total)
    }
    in-words(label: "In words", inline: true, size: 9)
    pay-to(side: 50)
    terms
  }, totals(size: 9.5, big: 11.5, due-size: 11.5) + v(14 * px) + sign(width: 130, height: 30)))
  foot
}

#(model-classic: classic, model-modern: modern, model-bold: bold-header, model-compact: compact).at(d.model)()
