// Price labels. `labels.rs` says where everything goes, in thousandths of a millimetre.
#let d = json("/d.json")
#let um = 0.001mm
#set page(width: d.page.at(0) * um, height: d.page.at(1) * um, margin: 0pt)
#set document(title: "Labels")
#set text(font: ("Inter", "Noto Sans Malayalam", "Noto Sans Devanagari"), lang: "en", hyphenate: false, top-edge: 0.95em, bottom-edge: -0.25em)
#let (w, h) = d.label.map(v => v * um)
#let room = w - 2 * d.pad * um

// One line: a little smaller if it is too long, and then cut, with an end that says so.
// What must stay whole (a price, a barcode's number) is only made smaller.
#let line-of(t) = context {
  let look(s, k) = text(size: t.size * 1pt * k, weight: if t.bold { 700 } else { 400 }, s)
  let whole = measure(look(t.text, 1)).width
  if whole <= room { look(t.text, 1) } else if t.whole or whole * 0.8 <= room { look(t.text, room / whole) } else {
    let parts = t.text.clusters()
    let (lo, hi) = (0, parts.len())
    while lo + 1 < hi {
      let mid = calc.quo(lo + hi, 2)
      if measure(look(parts.slice(0, mid).join().trim() + "…", 0.8)).width <= room { lo = mid } else { hi = mid }
    }
    look(parts.slice(0, lo).join("").trim() + "…", 0.8)
  }
}

#let draw(l) = box(width: w, height: h, clip: true, {
  for t in l.lines {
    place(top + left, dy: t.y * um, box(width: w, align(center, line-of(t))))
  }
})
#let texts = d.labels.map(l => if l == none { none } else { draw(l) })

#for (n, page) in d.pages.enumerate() {
  if n > 0 { pagebreak() }
  for (i, which) in page.enumerate() {
    if which == none { continue }
    let x = d.margin.at(0) + calc.rem(i, d.cols) * (d.label.at(0) + d.gap.at(0))
    let y = d.margin.at(1) + calc.quo(i, d.cols) * (d.label.at(1) + d.gap.at(1))
    if "test" in d {
      place(top + left, dx: x * um, dy: y * um, box(width: w, height: h, {
        place(rect(width: 100%, height: 100%, stroke: (thickness: 0.25mm, paint: black), inset: 0pt))
        place(center + horizon, line(length: 6mm, stroke: 0.25mm))
        place(center + horizon, line(length: 6mm, angle: 90deg, stroke: 0.25mm))
        place(top + center, dy: 1mm, text(size: 6pt, d.test))
      }))
      continue
    }
    place(top + left, dx: x * um, dy: y * um, texts.at(which))
    let b = d.labels.at(which).bars
    if b != none {
      // on a dot of the printer, counted from the edge of the page
      let from = calc.round((x + b.x) / b.dot) * b.dot
      for (at, wide) in b.runs {
        place(top + left, dx: (from + at * b.module) * um, dy: (y + b.y) * um, rect(width: wide * b.module * um, height: b.high * um, fill: black, stroke: none))
      }
    }
  }
}
