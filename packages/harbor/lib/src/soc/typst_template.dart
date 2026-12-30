/// The Typst template that every generated page imports.
const String harborTypstTemplate = r'''
// Harbor document template. All style for the generated pages is in this file.

#let accent = rgb("#1f4e79")

#let harbor-doc(title: "", subtitle: "", version: "", breaks: true, body) = {
  set document(title: title)
  set page(
    paper: "a4",
    margin: (x: 2cm, y: 2.2cm),
    header: context {
      if counter(page).get().first() > 1 [
        #set text(8pt, fill: gray)
        #title #h(1fr) #version
      ]
    },
    footer: context [
      #set text(8pt, fill: gray)
      #h(1fr) #counter(page).display("1 / 1", both: true)
    ],
  )
  set text(font: "Liberation Sans", size: 10pt)
  set heading(numbering: "1.1")
  show heading.where(level: 1): it => {
    if breaks { pagebreak(weak: true) } else { v(0.6em) }
    set text(16pt, fill: accent)
    it
    v(0.4em)
  }
  // A level 2 heading starts the page of one peripheral.
  show heading.where(level: 2): it => {
    if breaks { pagebreak(weak: true) } else { v(0.4em) }
    set text(14pt, fill: accent)
    it
    v(0.3em)
  }
  show heading.where(level: 3): set text(12pt, fill: accent)
  show heading.where(level: 4): set text(10pt, fill: accent)
  show raw: set text(font: "DejaVu Sans Mono", size: 9pt)

  align(center + horizon)[
    #text(26pt, weight: "bold", fill: accent)[#title] \
    #v(0.5em)
    #text(14pt)[#subtitle] \
    #v(1em)
    #text(10pt, fill: gray)[#version]
  ]
  pagebreak()
  if breaks {
    show outline.entry.where(level: 1): it => {
      v(0.6em, weak: true)
      strong(it)
    }
    outline(title: [Contents], depth: 2, indent: auto)
  }
  body
}

#let head-row(..cells) = cells.pos().map(c => text(weight: "bold", fill: white)[#c])

#let grid-table(columns: (), header: (), rows: ()) = table(
  columns: columns,
  stroke: 0.4pt + gray,
  inset: 5pt,
  fill: (_, y) => if y == 0 { accent } else if calc.even(y) { rgb("#eef3f8") },
  ..head-row(..header),
  ..rows.flatten(),
)

// regs: array of (offset, name, access, reset, description)
#let register-table(regs) = grid-table(
  columns: (auto, auto, auto, auto, 1fr),
  header: ("Offset", "Name", "Access", "Reset", "Description"),
  rows: regs.map(r => (raw(r.at(0)), strong(r.at(1)), r.at(2), raw(r.at(3)), r.at(4))),
)

// Draws the bit layout of bits hi down to lo of one register, high bit on the left.
// fields: array of (msb, lsb, name)
#let bit-strip-row(fields, hi, lo) = {
  let cells = ()
  let bit = hi
  for f in fields {
    if bit > f.at(0) {
      cells.push(table.cell(colspan: bit - f.at(0), fill: rgb("#f2f2f2"))[#text(7pt, fill: gray)[reserved]])
    }
    let w = f.at(0) - f.at(1) + 1
    let label = text(7pt)[#f.at(2)]
    cells.push(table.cell(colspan: w)[#if w < 3 { rotate(-90deg, reflow: true, label) } else { label }])
    bit = f.at(1) - 1
  }
  if bit >= lo {
    cells.push(table.cell(colspan: bit - lo + 1, fill: rgb("#f2f2f2"))[#text(7pt, fill: gray)[reserved]])
  }
  table(
    columns: (1fr,) * (hi - lo + 1),
    inset: 2pt,
    stroke: 0.4pt + gray,
    align: center,
    ..range(hi, lo - 1, step: -1).map(b => text(6pt, fill: gray)[#b]),
    ..cells,
  )
}

// fields: array of (msb, lsb, name). width is 8, 16, 32 or 64.
#let bit-strip(fields, width: 32) = {
  let clip(fs, hi, lo) = fs
    .filter(f => f.at(1) <= hi and f.at(0) >= lo)
    .map(f => (calc.min(f.at(0), hi), calc.max(f.at(1), lo), f.at(2)))
  if width <= 32 {
    bit-strip-row(clip(fields, width - 1, 0), width - 1, 0)
  } else {
    bit-strip-row(clip(fields, 63, 32), 63, 32)
    v(2pt)
    bit-strip-row(clip(fields, 31, 0), 31, 0)
  }
}

// fields: array of (bits, name, access, reset, description), an optional
// sixth element, an array of (name, value, description), and an optional
// seventh element, true when a read of the field has a side effect.
#let read-effect(f) = f.len() > 6 and f.at(6)

#let field-table(fields) = {
  grid-table(
    columns: (auto, auto, auto, auto, 1fr),
    header: ("Bits", "Field", "Access", "Reset", "Description"),
    rows: fields.enumerate().map(((i, f)) => {
      let fill = if calc.odd(i) { rgb("#eef3f8") }
      let access = if read-effect(f) [#f.at(2)#super[R]] else { f.at(2) }
      let row = (raw(f.at(0)), strong(f.at(1)), access, raw(f.at(3)), f.at(4))
        .map(c => table.cell(fill: fill)[#c])
      let values = if f.len() > 5 { f.at(5) } else { () }
      if values.len() > 0 {
        row + (
          table.cell(colspan: 4, stroke: none, fill: fill)[],
          table.cell(fill: fill)[
            #table(
              columns: (auto, auto, 1fr),
              inset: 3pt,
              stroke: 0.3pt + gray,
              ..values.map(v => (raw(v.at(0)), raw(v.at(1)), v.at(2))).flatten(),
            )
          ],
        )
      } else {
        row
      }
    }),
  )
  if fields.any(read-effect) {
    text(8pt)[#super[R] A read of this field changes the device state, such as a FIFO pop.]
  }
}

#let register(name, offset, desc, strip, fields, width: 32) = {
  block(breakable: false)[
    ==== #name (offset #raw(offset))
    #desc
    #v(0.3em)
    #bit-strip(strip, width: width)
    #v(0.3em)
    #field-table(fields)
  ]
}

#let kind-fill(kind) = if kind == "core" { rgb("#e8e0f4") } else if kind == "master" { rgb("#d6e4f0") } else if kind == "irqc" { rgb("#fde9d9") } else if kind == "mem" { rgb("#e2efda") } else { white }

// A string with a line break point after each dot, underscore, comma and dash.
#let breakable(s) = s.replace(regex("[._,-]"), m => m.text + "\u{200B}")

// A box of one block. note is a line under the name, such as the base address.
// clock is the domain of the block, tags are its other domains.
#let dev-box(name, kind: "dev", note: none, irq: none, clock: none, tags: none, height: auto) = rect(
  width: 100%,
  height: height,
  inset: 4pt,
  radius: 2pt,
  stroke: 0.6pt + accent,
  fill: kind-fill(kind),
)[
  #set align(center)
  #set par(leading: 0.4em)
  #text(8pt, weight: "bold")[#breakable(name)]
  #if note != none [\ #text(6pt, font: "DejaVu Sans Mono")[#note]]
  #if irq != none [\ #text(6pt, fill: gray)[IRQ #irq]]
  #if clock != none [\ #text(6pt, fill: gray)[#clock]]
  #if tags != none { for t in tags [\ #text(6pt, fill: rgb("#c00000"), weight: "bold")[#t]] }
]

// A vertical bus line with an optional crossing label beside it.
#let stub(label: none) = align(center, box(width: 0pt, height: 6mm, {
  place(top + left, line(start: (0pt, 0pt), end: (0pt, 6mm), stroke: 1pt + accent))
  if label != none {
    place(horizon + left, dx: 3pt, text(6pt, fill: rgb("#c00000"), weight: "bold")[#label])
  }
}))

// A box of the master m, (name, cdc, clock, tags).
#let master-box(m, height: auto) = dev-box(m.at(0), kind: "master", clock: m.at(2), tags: m.at(3), height: height)

// The clear space on each side of a bus line, for its crossing label.
#let line-side() = 3pt + measure(text(6pt, weight: "bold")[CDC]).width + 8pt

// The least box width that keeps the clock and tag lines on one line and the
// name on two lines at most.
#let master-min-width(masters) = calc.max(..masters.map(m => {
  let t(s, size) = measure(text(size, weight: "bold")[#breakable(s)]).width
  let lines = (t(m.at(0), 8pt) / 2,)
  if m.at(2) != none { lines.push(t(m.at(2), 6pt)) }
  if m.at(3) != none { lines += m.at(3).map(x => t(x, 6pt)) }
  calc.max(..lines) + 16pt
}))

// The parts of the width w that no interval of blocked covers. The outer
// parts go half a gutter past the edges, so the outer boxes are flush.
#let free-slots(w, blocked) = {
  let slots = ()
  let at = -6pt
  for b in blocked.sorted(key: b => b.at(0)) {
    if b.at(0) > at { slots.push((at, b.at(0))) }
    at = calc.max(at, b.at(1))
  }
  if w + 6pt > at { slots.push((at, w + 6pt)) }
  slots
}

// The centers of n boxes of width bw in the slots, from left to right. Each
// box goes to the slot with the most free space for its size, and the boxes
// of a slot share it equally. None when the boxes do not fit.
#let spread(slots, n, bw) = {
  let caps = slots.map(s => calc.floor((s.at(1) - s.at(0)) / (bw + 12pt)))
  let used = slots.map(_ => 0)
  for _ in range(n) {
    let best = none
    for (i, c) in caps.enumerate() {
      if used.at(i) < c {
        let f = (c - used.at(i)) / c
        if best == none or f > best.at(1) { best = (i, f) }
      }
    }
    if best == none { return none }
    used.at(best.at(0)) += 1
  }
  slots.zip(used).map(((s, u)) => range(u).map(j => s.at(0) + (j + 0.5) * (s.at(1) - s.at(0)) / u)).flatten()
}

// k of the items xs, spread evenly over them.
#let pick(xs, k) = range(k).map(i => xs.at(calc.floor((i + 0.5) * xs.len() / k)))

// The box centers of each row, top row first, for n boxes of width bw in r
// rows between the core lines at xs. The rows are a brick pattern: each row
// is offset from the row below, so the bus line of a box passes in a gap of
// every row below it. None when the boxes do not fit.
#let master-rows(w, xs, side, n, r, bw) = {
  let d = bw / 2 + 9pt
  let s = calc.max(bw + 12pt, (r - 1) * d + bw / 2 + 9pt)
  let slots = free-slots(w, xs.map(x => (x - side, x + side)))
  let pos = range(r).map(k => slots.map(sl => {
    let a = sl.at(0) + 6pt + bw / 2 + k * d
    let cs = ()
    while a + bw / 2 <= sl.at(1) - 6pt {
      cs.push(a)
      a += s
    }
    cs
  }).flatten())
  if pos.map(p => p.len()).sum() < n { return none }
  let used = pos.map(_ => 0)
  for _ in range(n) {
    let best = none
    for (k, p) in pos.enumerate() {
      if used.at(k) < p.len() {
        let f = (p.len() - used.at(k)) / p.len()
        if best == none or f > best.at(1) { best = (k, f) }
      }
    }
    used.at(best.at(0)) += 1
  }
  range(r).rev().filter(k => used.at(k) > 0).map(k => pick(pos.at(k), used.at(k)))
}

// The masters in rows of boxes of one width, clear of the bus lines at xs,
// each with a line from its bottom to the bar. A row takes the height of its
// tallest box, and the first row starts at y0. The widest boxes in the fewest
// rows win. Gives the height and the drawing.
#let master-bus(masters, w, xs, y0) = {
  let n = masters.len()
  if n == 0 { return (height: 6mm, body: none) }
  let side = line-side()
  let minw = calc.min(master-min-width(masters), w)
  let found = none
  let bw = (w + 12pt) / n - 12pt
  while found == none and bw >= minw {
    let cs = spread(free-slots(w, xs.map(x => (x - side, x + side))), n, bw)
    if cs != none { found = ((cs,), bw) }
    bw -= 2pt
  }
  // More rows at the least width first, then narrower boxes. The crossing
  // labels are under the last row, so a core line needs only a margin here.
  let bw = minw
  while found == none and bw >= 24pt {
    for r in range(2, n + 1) {
      let rows = master-rows(w, xs, 9pt, n, r, bw)
      if rows != none {
        found = (rows, bw)
        break
      }
    }
    bw -= 2pt
  }
  if found == none {
    let k = calc.max(1, calc.floor((w + 12pt) / (minw + 12pt)))
    let rows = range(calc.ceil(n / k)).map(i => spread(((-6pt, w + 6pt),), calc.min(k, n - i * k), minw))
    found = (rows, minw)
  }
  let (rows, bw) = found
  let s = 1pt + accent
  let placed = ()
  let i = 0
  let y = y0
  for cs in rows {
    let ms = masters.slice(i, i + cs.len())
    let rh = calc.max(..ms.map(m => measure(block(width: bw, master-box(m))).height))
    placed.push((y, rh, ms.zip(cs)))
    y += rh + 4mm
    i += cs.len()
  }
  let h = y - 4mm + 6mm
  (height: h, body: {
    for (y, rh, row) in placed {
      for (m, x) in row {
        place(top + left, dx: x - bw / 2, dy: y, block(width: bw, master-box(m, height: rh)))
        place(top + left, line(start: (x, y + rh), end: (x, h), stroke: s))
        if m.at(1) != none {
          place(top + left, dx: x + 3pt, dy: h - 6mm / 2 - 3pt, text(6pt, fill: rgb("#c00000"), weight: "bold")[#m.at(1)])
        }
      }
    }
  })
}

// Bus lines from the cores box straight down to the bar. A core with a link is
// its own bus master and its line drops from the center of its box. The masters
// with no core fill the row around the lines. The columns match the grid that
// draws the cores.
#let core-bus(cores, masters) = layout(size => {
  let w = size.width
  let k = calc.min(cores.len(), 4)
  let cw = (w - 12pt - 4pt * (k - 1)) / k
  let step = cw + 4pt
  let links = cores.enumerate().filter(x => x.at(1).at(2) != none)
  let xs = links.map(l => 6pt + calc.rem(l.at(0), 4) * step + cw / 2).sorted().dedup()
  let mb = master-bus(masters, w, xs, 3mm)
  let h = mb.height
  let s = 1pt + accent
  box(width: w, height: h, {
    for (i, c) in links {
      let x = 6pt + calc.rem(i, 4) * step + cw / 2
      place(top + left, line(start: (x, 0pt), end: (x, h), stroke: s))
      if c.at(2) != "" {
        place(top + left, dx: x + 3pt, dy: h - 6mm / 2 - 3pt, text(6pt, fill: rgb("#c00000"), weight: "bold")[#c.at(2)])
      }
    }
    mb.body
  })
})

// A row of masters with no core lines.
#let master-row(masters) = layout(size => {
  let mb = master-bus(masters, size.width, (), 0pt)
  box(width: size.width, height: mb.height, mb.body)
})

// cores: array of (name, isa, link, clock or none, tags or none), link is none
//   for a core with no master, else the crossing label of its master or ""
// cores-label: label of the cores box, with the clocks of the harts
// masters: array of (name, cdc, clock or none, tags or none), cdc is a label
//   or none, tags are the other domains of the master
// fabric: label of the fabric bar
// domains: array of (name, clock, source, crossing label or none, devices)
//   device: (name, kind, base, irq or none, tags or none)
// others: array of (name, clock, source, users), the domains with no device
//   on the fabric
#let block-diagram(cores: (), cores-label: "cores", masters: (), fabric: "", domains: (), others: ()) = {
  set block(spacing: 0pt)
  if cores.len() > 0 {
    rect(width: 100%, inset: 6pt, radius: 3pt, stroke: (paint: gray, dash: "dashed"))[
      #text(7pt, fill: gray)[#cores-label]
      #v(3pt)
      #grid(
        columns: (1fr,) * calc.min(cores.len(), 4),
        gutter: 4pt,
        ..cores.map(c => dev-box(c.at(0), kind: "core", note: c.at(1), clock: c.at(3), tags: c.at(4))),
      )
    ]
    if cores.any(c => c.at(2) != none) { core-bus(cores, masters) } else if masters.len() == 0 { stub() }
  }
  if masters.len() > 0 and not cores.any(c => c.at(2) != none) {
    if cores.len() > 0 { stub() }
    master-row(masters)
  }
  rect(width: 100%, inset: 5pt, fill: accent, radius: 2pt)[
    #align(center)[#text(8pt, fill: white, weight: "bold")[#fabric]]
  ]
  let weights = domains.map(d => calc.max(calc.min(d.at(4).len(), 3), 2) * 1fr)
  grid(
    columns: weights,
    column-gutter: 10pt,
    ..domains.map(d => stub(label: d.at(3))),
    ..domains.map(d => rect(
      width: 100%,
      inset: 6pt,
      radius: 3pt,
      stroke: (paint: gray, dash: "dashed"),
    )[
      #text(7pt, fill: gray)[clock domain #strong(d.at(0)), #d.at(1) \ #d.at(2)]
      #v(3pt)
      #grid(
        columns: (1fr,) * calc.min(d.at(4).len(), if d.at(4).len() > 4 { 4 } else { 2 }),
        gutter: 4pt,
        ..d.at(4).map(x => dev-box(x.at(0), kind: x.at(1), note: x.at(2), irq: x.at(3), tags: x.at(4))),
      )
    ]),
  )
  if others.len() > 0 {
    v(8pt)
    text(7pt, fill: gray)[Clock domains with no device on the fabric]
    v(3pt)
    grid(
      columns: (1fr,) * calc.min(others.len(), 3),
      gutter: 10pt,
      ..others.map(o => rect(
        width: 100%,
        inset: 6pt,
        radius: 3pt,
        stroke: (paint: gray, dash: "dashed"),
      )[
        #text(7pt, fill: gray)[clock domain #strong(o.at(0)), #o.at(1) \ #o.at(2)]
        #v(3pt)
        #text(7pt)[#o.at(3)]
      ]),
    )
  }
  let kinds = domains.map(d => d.at(4).map(x => x.at(1))).flatten()
  let crossing = cores.any(c => c.at(2) == "CDC") or masters.any(m => m.at(1) != none) or domains.any(d => d.at(3) != none)
  let tagged = cores.any(c => c.at(4) != none) or masters.any(m => m.at(3) != none) or domains.any(d => d.at(4).any(x => x.at(4) != none))
  let legend = (
    if cores.len() > 0 { dev-box("core", kind: "core") },
    if masters.len() > 0 { dev-box("bus master", kind: "master") },
    if "irqc" in kinds { dev-box("interrupt controller", kind: "irqc") },
    if "mem" in kinds { dev-box("memory", kind: "mem") },
    if crossing { text(7pt)[#text(fill: rgb("#c00000"), weight: "bold")[CDC] = clock crossing on the fabric port] },
    if tagged { text(7pt)[#text(fill: rgb("#c00000"), weight: "bold")[#"+ domain"] = a second clock domain in the block] },
  ).filter(x => x != none)
  v(8pt)
  grid(columns: 6, column-gutter: 8pt, ..legend)
}

// rows: array of (name, title, base, size, domain, interrupts)
#let device-table(rows) = grid-table(
  columns: (auto, 1fr, auto, auto, auto, auto),
  header: ("Name", "Title", "Base", "Size", "Clock domain", "Interrupts"),
  rows: rows.map(r => (strong(r.at(0)), r.at(1), raw(r.at(2)), raw(r.at(3)), r.at(4), r.at(5))),
)

// rows: array of (base, end, size, name, compatible, domain)
#let memory-map(rows) = grid-table(
  columns: (auto, auto, auto, 1fr, 1fr, auto),
  header: ("Base", "End", "Size", "Name", "Compatible", "Clock domain"),
  rows: rows.map(r => (raw(r.at(0)), raw(r.at(1)), raw(r.at(2)), strong(breakable(r.at(3))), raw(breakable(r.at(4))), r.at(5))),
)

// rows: array of (controller, line, device, target, crossing)
#let irq-table(rows) = grid-table(
  columns: (auto, auto, 1fr, auto, auto),
  header: ("Controller", "Line", "Device", "Target", "Crossing"),
  rows: rows.map(r => (r.at(0), raw(r.at(1)), strong(r.at(2)), r.at(3), r.at(4))),
)

// rows: array of (name, frequency, source, primary, devices)
#let clock-table(rows) = grid-table(
  columns: (auto, auto, auto, auto, 1fr),
  header: ("Clock domain", "Frequency", "Source", "Primary", "Devices"),
  rows: rows.map(r => (strong(r.at(0)), r.at(1), r.at(2), r.at(3), r.at(4))),
)

// rows: array of (signal, site, type, standard, voltage, function)
#let pin-table(rows) = {
  set text(8pt)
  grid-table(
    columns: (auto, auto, auto, auto, auto, 1fr),
    header: ("Signal", "Site", "Type", "Standard", "Voltage", "Function"),
    rows: rows.map(r => (raw(r.at(0)), raw(r.at(1)), r.at(2), raw(r.at(3)), if r.at(4) == "" [-] else [#r.at(4)], r.at(5))),
  )
}

// rows: array of (key, value)
#let info-table(rows) = grid-table(
  columns: (auto, 1fr),
  header: ("Item", "Value"),
  rows: rows.map(r => (strong(r.at(0)), r.at(1))),
)
''';
