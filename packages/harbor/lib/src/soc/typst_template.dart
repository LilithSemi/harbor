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
  show heading.where(level: 2): set text(12pt, fill: accent)
  show raw: set text(font: "DejaVu Sans Mono", size: 9pt)

  align(center + horizon)[
    #text(26pt, weight: "bold", fill: accent)[#title] \
    #v(0.5em)
    #text(14pt)[#subtitle] \
    #v(1em)
    #text(10pt, fill: gray)[#version]
  ]
  pagebreak()
  if breaks { outline(depth: 2) }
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

// fields: array of (bits, name, access, reset, description) and an optional
// sixth element, an array of (name, value, description).
#let field-table(fields) = grid-table(
  columns: (auto, auto, auto, auto, 1fr),
  header: ("Bits", "Field", "Access", "Reset", "Description"),
  rows: fields.enumerate().map(((i, f)) => {
    let fill = if calc.odd(i) { rgb("#eef3f8") }
    let row = (raw(f.at(0)), strong(f.at(1)), f.at(2), raw(f.at(3)), f.at(4))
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

#let register(name, offset, desc, strip, fields, width: 32) = {
  block(breakable: false)[
    === #name (offset #raw(offset))
    #desc
    #v(0.3em)
    #bit-strip(strip, width: width)
    #v(0.3em)
    #field-table(fields)
  ]
}

#let dev-box(name, kind: "dev", irq: none) = {
  let fill = if kind == "master" { rgb("#d6e4f0") } else if kind == "irqc" { rgb("#fde9d9") } else if kind == "mem" { rgb("#e2efda") } else { white }
  box(
    width: 100%,
    inset: 4pt,
    radius: 2pt,
    stroke: 0.6pt + accent,
    fill: fill,
  )[
    #align(center)[
      #text(8pt, weight: "bold")[#name]
      \ #text(6pt, fill: gray)[#if irq != none [IRQ #irq] else [#sym.space.nobreak]]
    ]
  ]
}

#let stub(label: none) = align(center)[
  #stack(
    dir: ttb,
    line(length: 6mm, angle: 90deg, stroke: 1pt + accent),
    if label != none { text(6pt, fill: rgb("#c00000"), weight: "bold")[#label] },
  )
]

// masters: array of (name, cdc), cdc is a label or none
// fabric: label of the fabric bar
// domains: array of (name, clock, crossing label or none, devices)
//   device: (name, kind, irq)
#let block-diagram(masters: (), fabric: "", domains: ()) = {
  set block(spacing: 0pt)
  if masters.len() > 0 {
    grid(
      columns: (1fr,) * masters.len(),
      column-gutter: 12pt,
      ..masters.map(m => dev-box(m.at(0), kind: "master")),
    )
    grid(columns: (1fr,) * masters.len(), ..masters.map(m => stub(label: m.at(1))))
  }
  rect(width: 100%, inset: 5pt, fill: accent, radius: 2pt)[
    #align(center)[#text(8pt, fill: white, weight: "bold")[#fabric]]
  ]
  let weights = domains.map(d => calc.max(calc.min(d.at(3).len(), 3), 2) * 1fr)
  grid(
    columns: weights,
    column-gutter: 10pt,
    ..domains.map(d => stub(label: d.at(2))),
    ..domains.map(d => rect(
      width: 100%,
      inset: 6pt,
      radius: 3pt,
      stroke: (paint: gray, dash: "dashed"),
    )[
      #text(7pt, fill: gray)[clock domain #strong(d.at(0)), #d.at(1)]
      #v(3pt)
      #grid(
        columns: (1fr,) * calc.min(d.at(3).len(), if d.at(3).len() > 4 { 4 } else { 2 }),
        gutter: 4pt,
        ..d.at(3).map(x => dev-box(x.at(0), kind: x.at(1), irq: x.at(2))),
      )
    ]),
  )
  v(4pt)
  grid(
    columns: 4,
    column-gutter: 10pt,
    dev-box("bus master", kind: "master"),
    dev-box("interrupt controller", kind: "irqc"),
    dev-box("memory", kind: "mem"),
    text(7pt)[#text(fill: rgb("#c00000"), weight: "bold")[CDC] = clock crossing on the fabric port],
  )
}

// rows: array of (base, end, size, name, compatible, domain)
#let memory-map(rows) = grid-table(
  columns: (auto, auto, auto, 1fr, auto, auto),
  header: ("Base", "End", "Size", "Name", "Compatible", "Clock domain"),
  rows: rows.map(r => (raw(r.at(0)), raw(r.at(1)), raw(r.at(2)), strong(r.at(3)), raw(r.at(4)), r.at(5))),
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
