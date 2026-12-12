#let d = json("/data.json")
#set document(title: "Tax Invoice " + d.number, author: d.seller.name_en)
#set page(paper: "a4", margin: (x: 12mm, y: 12mm))
#set text(font: ("Inter", "Noto Sans Malayalam", "Noto Sans Devanagari", "Noto Sans Tamil", "Noto Sans"), size: 8.5pt, lang: "en")
#set par(leading: 0.55em)
#let muted = luma(90)
#let line-c = luma(180)

#grid(
  columns: (1fr, auto),
  align: (left, right),
  [
    #text(size: 15pt, weight: "bold")[#d.seller.name] \
    #text(size: 10pt)[#d.seller.name_en] \
    #d.seller.address \
    GSTIN: *#d.seller.gstin* #h(6pt) State: #d.seller.state (#d.seller.state_code) \
    Phone: #d.seller.phone
  ],
  [
    #text(size: 16pt, weight: "bold")[TAX INVOICE] \
    #text(fill: muted)[Original for recipient] \
    Invoice no: *#d.number* \
    Date: #d.date \
    Place of supply: #d.place_of_supply
  ],
)
#v(4pt)
#line(length: 100%, stroke: 0.6pt + line-c)
#grid(
  columns: (1fr, 1fr),
  gutter: 10pt,
  [
    #text(fill: muted, size: 7.5pt)[BILL TO] \
    *#d.buyer.name* \
    #d.buyer.address \
    GSTIN: *#d.buyer.gstin* #h(6pt) State: #d.buyer.state (#d.buyer.state_code)
  ],
  [
    #text(fill: muted, size: 7.5pt)[SHIP TO] \
    *#d.ship_to.name* \
    #d.ship_to.address
  ],
)
#v(4pt)
#table(
  columns: (auto, 1fr, auto, auto, auto, auto, auto, auto, auto, auto),
  stroke: (x, y) => if y == 0 { (bottom: 0.6pt + black) } else { (bottom: 0.3pt + line-c) },
  inset: (x: 4pt, y: 4pt),
  align: (x, y) => if x == 1 { left } else if x <= 2 { center } else { right },
  table.header(
    [*\#*], [*Item*], [*HSN*], [*Qty*], [*Rate ₹*], [*Taxable ₹*], [*GST %*], [*CGST ₹*], [*SGST ₹*], [*Amount ₹*],
  ),
  ..d.lines.enumerate().map(((i, l)) => (
    str(i + 1), l.name, l.hsn, l.qty, l.rate, l.taxable, l.gst_rate, l.cgst, l.sgst, l.amount,
  )).flatten()
)
#v(2pt)
#grid(
  columns: (1fr, 62mm),
  gutter: 10pt,
  [
    #text(fill: muted, size: 7.5pt)[HSN SUMMARY]
    #table(
      columns: (auto, auto, auto, auto, auto, auto),
      stroke: (x, y) => if y == 0 { (bottom: 0.6pt + black) } else { (bottom: 0.3pt + line-c) },
      inset: (x: 4pt, y: 3pt),
      align: (x, y) => if x == 0 { left } else { right },
      table.header([*HSN*], [*Rate*], [*Taxable ₹*], [*CGST ₹*], [*SGST ₹*], [*Total tax ₹*]),
      ..d.hsn.map(h => (h.hsn, h.rate, h.taxable, h.cgst, h.sgst, h.tax)).flatten()
    )
    #v(4pt)
    #text(fill: muted, size: 7.5pt)[AMOUNT IN WORDS] \
    *#d.words*
    #v(6pt)
    #grid(
      columns: (auto, 1fr),
      gutter: 8pt,
      image("/qr.svg", width: 28mm),
      [
        #text(fill: muted, size: 7.5pt)[PAY BY UPI] \
        Scan to pay *₹ #d.grand_total* \
        UPI ID: #d.seller.upi \
        #v(4pt)
        Bank: #d.seller.bank
      ],
    )
  ],
  [
    #table(
      columns: (1fr, auto),
      stroke: none,
      inset: (x: 3pt, y: 3pt),
      align: (left, right),
      [Taxable value], [₹ #d.taxable],
      [CGST], [₹ #d.cgst],
      [SGST], [₹ #d.sgst],
      [Round off], [₹ #d.round_off],
      table.hline(stroke: 0.8pt),
      [*Grand total*], [*₹ #d.grand_total*],
    )
    #v(14mm)
    #align(right)[For *#d.seller.name_en* \ #v(10mm) Authorised signatory]
  ],
)
#v(1fr)
#line(length: 100%, stroke: 0.4pt + line-c)
#text(size: 7pt, fill: muted)[#d.footer]
