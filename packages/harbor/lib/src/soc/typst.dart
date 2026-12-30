import '../peripherals/register_map.dart';
import 'doc_facts.dart';
import 'svd.dart';
import 'typst_template.dart';

String _s(String v) => harborTypstString(v);
String _c(String v) => '[#${_s(v)}]';

// A paragraph at the top level of a page.
String _p(String v) => '#par(${_s(v)})';
String _hex(int v, int digits) =>
    '0x${v.toRadixString(16).padLeft(digits, '0')}';
String _bigHex(BigInt v, int digits) =>
    '0x${v.toRadixString(16).padLeft(digits, '0')}';
String _list(List<String> items) =>
    '(${items.join(', ')}${items.isEmpty ? '' : ','})';

String _mhz(int hz) {
  var t = (hz / 1e6).toStringAsFixed(3);
  t = t.replaceFirst(RegExp(r'\.?0+$'), '');
  return '$t MHz';
}

final _altRegister = RegExp(r'^(B\d+_)?(ALT|FUNC)\d*$');

/// Writes the Typst pages of a SoC manual from its facts.
class HarborTypstGenerator {
  final HarborDocFacts facts;

  const HarborTypstGenerator(this.facts);

  static String _page(HarborDocDevice d, [HarborSvdPeripheral? extra]) =>
      extra == null
      ? 'peripherals/${d.name}.typ'
      : 'peripherals/${d.name}-${extra.name.toLowerCase()}.typ';

  /// The generated pages, by path under the doc directory.
  Map<String, String> generate() {
    final pages = <String, String>{'harbor.typ': harborTypstTemplate};
    final order = <String>[];
    for (final d in facts.devices) {
      pages[_page(d)] = _device(d, d.svd.isEmpty ? null : d.svd.first, true);
      order.add(_page(d));
      for (final x in d.svd.skip(1)) {
        pages[_page(d, x)] = _device(d, x, false);
        order.add(_page(d, x));
      }
    }
    pages['block-diagram.typ'] = _blockDiagram();
    pages['memory-map.typ'] = _memoryMap();
    pages['interrupts.typ'] = _interrupts();
    pages['clocks.typ'] = _clocks();
    final powerUp = facts.powerUp;
    if (powerUp != null) pages['power-up.typ'] = _powerUp(powerUp);
    final sections = [
      for (final (i, s) in facts.sections.indexed)
        ('section-${i + 1}.typ', _section(s)),
    ];
    for (final (path, page) in sections) {
      pages[path] = page;
    }
    pages['pinout.typ'] = _pinout();
    pages['peripherals.typ'] = _peripherals();
    final width = facts.fabricDataWidth;
    final version = width == null
        ? facts.fabricKind
        : '${facts.fabricKind} $width-bit';
    final top = StringBuffer()
      ..writeln('#import "harbor.typ": *')
      ..writeln(
        '#show: harbor-doc.with(title: ${_s(facts.title)}, '
        'subtitle: "SoC manual", version: ${_s(version)})',
      );
    for (final p in [
      'block-diagram.typ',
      'memory-map.typ',
      'interrupts.typ',
      'clocks.typ',
      if (powerUp != null) 'power-up.typ',
      for (final (path, _) in sections) path,
      'pinout.typ',
      'peripherals.typ',
      ...order,
    ]) {
      top.writeln('#include ${_s(p)}');
    }
    pages['${facts.name}.typ'] = top.toString();
    return pages;
  }

  // A chapter page, or with [nested] the page of one peripheral.
  String _head(String title, {bool nested = false}) =>
      '#import "${nested ? '../' : ''}harbor.typ": *\n'
      '#heading(level: ${nested ? 2 : 1}, ${_s(title)})\n';

  String _device(HarborDocDevice d, HarborSvdPeripheral? svd, bool info) {
    final b = StringBuffer(
      _head(
        svd == null || info
            ? '${d.title} (${d.name})'
            : '${svd.name} (${d.name})',
        nested: true,
      ),
    );
    if (info) {
      if (d.description.isNotEmpty) b.writeln(_p(d.description));
      final rows = [
        ('Compatible', d.compatible ?? '-'),
        ('Base', _hex(d.base, 8)),
        ('Size', _hex(d.size, 8)),
        ('Clock domain', d.domain),
        ('Crossing', _crossing(d)),
        (
          'Interrupts',
          d.irqs.isEmpty
              ? '-'
              : '${d.irqs.join(', ')} on ${d.controller ?? '-'}',
        ),
      ];
      b.writeln(
        '#info-table(${_list([for (final r in rows) '(${_s(r.$1)}, ${_c(r.$2)})'])})',
      );
      for (final s in d.sections) {
        b.writeln('#heading(level: 3, ${_s(s.title)})');
        b.writeln(_p(s.text));
        if (s.rows.isEmpty) continue;
        b.writeln(
          '#info-table(${_list([for (final r in s.rows) '(${_s(r.$1)}, ${_c(r.$2)})'])})',
        );
      }
    } else if (svd != null) {
      if (svd.description != null) b.writeln(_p(svd.description!));
      final rows = [
        ('Device', '${d.title} (${d.name})'),
        ('Base', _hex(svd.baseAddress, 8)),
        ('Size', _hex(svd.size, 8)),
      ];
      b.writeln(
        '#info-table(${_list([for (final r in rows) '(${_s(r.$1)}, ${_c(r.$2)})'])})',
      );
    }
    final map = svd?.registers;
    if (map == null) return b.toString();
    b.writeln('#heading(level: 3, "Registers")');
    b.writeln(_p(map.description));
    final rows = <String>[
      for (final r in map.registers)
        '(${_s(_where(r))}, '
            '${_s(r.count > 1 ? '${r.name}[n]' : r.name)}, '
            '${_s(_regAccess(r))}, '
            '${_s(_bigHex(map.resetOf(r), map.widthOf(r) ~/ 4))}, '
            '${_c(r.count > 1 ? '${r.description} n is 0 to ${r.count - 1}.' : r.description)})',
      for (final w in map.windows)
        '(${_s(_hex(w.offset, 4))}, ${_s(w.name)}, ${_s(w.access.label)}, "-", '
            '${_c('${w.description} Size ${w.size} bytes.')})',
    ];
    b.writeln('#register-table(${_list(rows)})');
    for (final bank in map.banks) {
      b.writeln(_p('Bank ${bank.name}: ${bank.description}'));
    }
    for (final r in map.registers) {
      final strip = [
        for (final f in r.fields.reversed)
          '(${f.msb}, ${f.bit}, ${_s(f.name)})',
      ];
      final fields = [
        for (final f in r.fields.reversed)
          '(${_s(f.width == 1 ? '${f.bit}' : '${f.msb}:${f.bit}')}, '
              '${_s(f.name)}, ${_s(f.access.label)}, '
              '${_s(f.source == HarborFieldSource.live ? '-' : _bigHex(f.resetBits >> f.bit, (f.width + 3) ~/ 4))}, '
              '${_c(f.description)}, '
              '${_list([for (final v in f.values) '(${_s(v.name)}, ${_s(_hex(v.value, 1))}, ${_c(v.description)})'])}${f.svdReadAction != null ? ', true' : ''})',
      ];
      b.writeln(
        '#register(${_s(r.name)}, ${_s(_where(r))}, ${_c(r.description)}, '
        '${_list(strip)}, ${_list(fields)}, width: ${map.widthOf(r)})',
      );
    }
    final alt = [
      for (final r in map.registers)
        if (_altRegister.hasMatch(r.name)) r,
    ];
    if (alt.isNotEmpty) {
      b.writeln('#heading(level: 3, "Alternate functions")');
      // A pin with no alternate function has no label and is left out.
      final own = {...d.lineNames};
      final pads = [
        for (final p in facts.pads)
          if (p.label.isNotEmpty &&
              (own.contains(p.pin) || own.contains(p.signal)))
            _pad(p, p.label),
      ];
      if (pads.isNotEmpty) {
        b.writeln('#pin-table(${_list(pads)})');
      } else {
        final rows = [
          for (final r in alt)
            for (final f in r.fields)
              '(${_s('${r.name}.${f.name}')}, ${_c(f.description)})',
        ];
        b.writeln('#info-table(${_list(rows)})');
      }
    }
    return b.toString();
  }

  static String _pad(HarborDocPad p, String function) =>
      '(${_s(p.signal)}, ${_s(p.site)}, ${_s(p.type)}, ${_s(p.standard)}, '
      '${_s(p.voltage)}, ${_s(function)})';

  static String _where(HarborRegister r) => r.count > 1
      ? '${_hex(r.offset, 4)} + n * ${_hex(r.stride, 1)}'
      : _hex(r.offset, 4);

  static String _regAccess(HarborRegister r) {
    final kinds = {for (final f in r.fields) f.access};
    if (kinds.length == 1) return kinds.first.label;
    if (kinds.length > 1) return 'mixed';
    return !r.writable ? 'ro' : (!r.readable ? 'wo' : 'rw');
  }

  String _crossing(HarborDocDevice d) {
    final inside = [
      for (final n in d.domains)
        facts.clockNets.containsKey(n) ? _clockLabel(n, ' ') : n,
    ];
    final parts = [
      if (d.fabricCrossed) 'CDC on the fabric port',
      if (d.otherDomains.isNotEmpty) 'inside: ${inside.join(', ')}',
    ];
    return parts.isEmpty ? 'none' : parts.join(', ');
  }

  // The index of the master box of [h]: its named master, else the master
  // that names the hart.
  int? _masterOf(HarborDocHart h) {
    final i = facts.masters.indexWhere(
      (m) => h.master != null ? m.name == h.master : m.hart == h.id,
    );
    return i < 0 ? null : i;
  }

  // A domain and its rate, such as `ddr, 83.333 MHz`. A name that is not in
  // the clock list, such as a PLL output, takes its rate from the clock nets,
  // or has no rate.
  String _clockLabel(String domain, [String gap = ', ']) {
    final hz =
        facts.clocks.where((c) => c.name == domain).firstOrNull?.frequency ??
        facts.clockNets[domain];
    return hz == null ? domain : '$domain$gap${_mhz(hz)}';
  }

  // The tags of the other domains of a block, such as `+ ddr 83.333 MHz`.
  String _tags(List<String> other) => other.isEmpty
      ? 'none'
      : _list([for (final d in other) _s('+ ${_clockLabel(d, ' ')}')]);

  static String _hartClock(HarborDocHart h, [String gap = ', ']) =>
      h.frequency == 0 ? h.domain : '${h.domain}$gap${_mhz(h.frequency)}';

  String _blockDiagram() {
    // A SoC with no clock list runs every device on the input port `clk`,
    // and its devices have the empty domain name.
    final plain = facts.clocks.isEmpty;
    final known = {for (final c in facts.clocks) c.name, if (plain) ''};
    for (final d in facts.devices) {
      if (!known.contains(d.domain)) {
        throw StateError(
          '${facts.name}: device ${d.name} is in clock domain "${d.domain}", '
          'which is not in the clock list.',
        );
      }
    }
    // Harts in a row with the same model, ISA, clock and master share a box.
    final groups = <List<HarborDocHart>>[];
    for (final h in facts.harts) {
      final last = groups.lastOrNull?.last;
      if (last != null &&
          last.id + 1 == h.id &&
          last.model == h.model &&
          last.isa == h.isa &&
          last.domain == h.domain &&
          last.frequency == h.frequency &&
          _masterOf(last) == _masterOf(h)) {
        groups.last.add(h);
      } else {
        groups.add([h]);
      }
    }
    final cores = <String>[];
    for (final g in groups) {
      final h = g.first;
      final ids = g.length == 1 ? 'hart ${h.id}' : 'harts ${h.id}-${g.last.id}';
      final name = h.model == null ? ids : '${h.model}, $ids';
      final mi = _masterOf(h);
      final link = mi == null
          ? 'none'
          : (facts.masters[mi].crossed ? '"CDC"' : '""');
      final tags = mi == null ? 'none' : _tags(facts.masters[mi].otherDomains);
      cores.add(
        '(${_s(name)}, ${_s(h.isa)}, $link, '
        '${h.domain.isEmpty ? 'none' : _s(_hartClock(h))}, $tags)',
      );
    }
    final owned = {
      for (final h in facts.harts)
        if (_masterOf(h) case final i?) i,
    };
    final coreClocks = {
      for (final h in facts.harts)
        if (h.domain.isNotEmpty) _hartClock(h, ' '),
    };
    final masters = [
      for (final (i, m) in facts.masters.indexed)
        if (!owned.contains(i))
          '(${_s(m.name)}, ${m.crossed ? '"CDC"' : 'none'}, '
              '${m.domain.isEmpty ? 'none' : _s(_clockLabel(m.domain))}, '
              '${_tags(m.otherDomains)})',
    ];
    final digits = facts.devices.any((d) => d.base + d.size - 1 > 0xffffffff)
        ? 16
        : 8;
    final domains = <String>[];
    final others = <String>[];
    final shown = plain
        ? const [
            HarborDocClock(
              name: 'clk',
              frequency: 0,
              source: 'input clk',
              primary: true,
              devices: [],
            ),
          ]
        : facts.clocks;
    for (final c in shown) {
      final ds = facts.devices
          .where((d) => d.domain == (plain ? '' : c.name))
          .toList();
      if (ds.isEmpty) {
        if (plain) continue;
        final users = c.devices.isEmpty
            ? 'No device or master uses it.'
            : 'Used by ${c.devices.join(', ')}.';
        others.add(
          '(${_s(c.name)}, ${_s(_mhz(c.frequency))}, ${_s(c.source)}, '
          '${_s(users)})',
        );
        continue;
      }
      final cdc = ds.any((d) => d.fabricCrossed) ? '"CDC"' : 'none';
      final devs = [
        for (final d in ds)
          '(${_s(d.name)}, ${_s(d.kind)}, ${_s(_hex(d.base, digits))}, '
              '${d.irqs.isEmpty ? 'none' : _s(d.irqs.join(','))}, '
              '${_tags(d.otherDomains)})',
      ];
      final rate = plain ? 'rate set by the host' : _mhz(c.frequency);
      domains.add(
        '(${_s(c.name)}, ${_s(rate)}, ${_s(c.source)}, $cdc, ${_list(devs)})',
      );
    }
    final fabricAt = plain && facts.fabricDomain.isEmpty
        ? 'clk'
        : facts.fabricDomain;
    final width = facts.fabricDataWidth;
    final fabric = width == null
        ? '${facts.fabricKind}, $fabricAt'
        : '${facts.fabricKind} $width-bit, $fabricAt';
    return '${_head('Block diagram')}#block-diagram(cores: ${_list(cores)}, '
        'cores-label: ${_s(['cores', ...coreClocks].join(', '))}, '
        'masters: ${_list(masters)}, fabric: ${_s(fabric)}, '
        'domains: ${_list(domains)}, others: ${_list(others)})\n';
  }

  String _peripherals() {
    final rows = [
      for (final d in facts.devices)
        '(${_s(d.name)}, ${_c(d.title)}, ${_s(_hex(d.base, 8))}, '
            '${_s(_hex(d.size, 1))}, ${_s(d.domain)}, '
            '${_s(d.irqs.isEmpty ? '-' : d.irqs.join(', '))})',
    ];
    return '${_head('Peripherals')}'
        '${_p('Each peripheral has its own section after this table.')}\n'
        '#device-table(${_list(rows)})\n';
  }

  String _memoryMap() {
    final wide = facts.memoryMap.any((r) => r.base + r.size - 1 > 0xffffffff);
    final digits = wide ? 16 : 8;
    final rows = [
      for (final r in facts.memoryMap)
        '(${_s(_hex(r.base, digits))}, ${_s(_hex(r.base + r.size - 1, digits))}, '
            '${_s(_hex(r.size, 1))}, ${_s(r.name)}, ${_s(r.compatible)}, '
            '${_s(r.domain)})',
    ];
    return '${_head('Memory map')}#memory-map(${_list(rows)})\n';
  }

  String _interrupts() {
    final rows = [
      for (final i in facts.interrupts)
        '(${_s(i.controller)}, ${_s('${i.line}')}, ${_s(i.device)}, '
            '${_s(i.target)}, ${_s(i.crossing)})',
    ];
    return '${_head('Interrupts')}#irq-table(${_list(rows)})\n';
  }

  String _clocks() {
    final rows = [
      for (final c in facts.clocks)
        '(${_s(c.name)}, ${_s(_mhz(c.frequency))}, ${_s(c.source)}, '
            '${_s(c.primary ? 'yes' : 'no')}, ${_c(c.devices.join(', '))})',
    ];
    return '${_head('Clocks')}#clock-table(${_list(rows)})\n';
  }

  static String _ns(double ns) =>
      '${ns.toStringAsFixed(3).replaceFirst(RegExp(r'\.?0+$'), '')} ns';

  static String _cycles(int n, String clock, int hz) {
    final text = '$n cycles of $clock';
    return hz == 0 ? text : '$text (${_ns(n * 1e9 / hz)})';
  }

  // A table whose column [wide] takes the free width, the last one by
  // default.
  static String _grid(
    List<String> header,
    List<List<String>> rows, {
    int? wide,
  }) {
    final cols = [
      for (var i = 0; i < header.length; i++)
        i == (wide ?? header.length - 1) ? '1fr' : 'auto',
    ];
    return '#grid-table(columns: ${_list(cols)}, '
        'header: ${_list([for (final h in header) _s(h)])}, '
        'rows: ${_list([
          for (final r in rows) _list([for (final c in r) _c(c)]),
        ])})';
  }

  String _wait(HarborDocDomainReset r, int inputHz) {
    final timer = _cycles(r.timerCycles, 'clk', inputHz);
    final from = r.timerAfterReset
        ? 'from the input reset release'
        : 'from power-up';
    final lock = r.lock;
    if (lock != null && r.afterLockCycles > 0) {
      final hz =
          facts.clocks
              .where((c) => c.name == r.afterLockClock)
              .firstOrNull
              ?.frequency ??
          0;
      return 'lock $lock, then '
          '${_cycles(r.afterLockCycles, r.afterLockClock, hz)}';
    }
    if (lock != null && r.timerCycles > 0) {
      return 'lock $lock or the timer end, whichever is first. Timer: '
          '$timer $from';
    }
    if (lock != null) return 'lock $lock';
    if (r.timerCycles > 0) return 'a timer of $timer $from';
    return r.syncStages == 0
        ? 'the input reset, with no synchronizer'
        : 'the input reset only';
  }

  String _powerUp(HarborDocPowerUp p) {
    final b = StringBuffer(_head('Power-up and reset'));
    b.writeln(
      _p(
        'This chapter gives the reset sources of this build and the order '
        'of events after power-up. The times come from the cycle counts and '
        'the clock rates that the generator knows. The generator does not '
        'know the lock time of a PLL, so a step that waits for a lock has '
        'no time. A time is the latest edge. A reset can release up to one '
        'cycle earlier for each clock crossing on its path.',
      ),
    );
    b.writeln('#heading(level: 3, numbering: none, "Reset sources")');
    b.writeln(
      _grid(
        ['Source', 'Signal', 'Hold', 'Resets'],
        [
          for (final s in p.sources)
            [
              s.name,
              s.signal,
              s.holdCycles == 0
                  ? '-'
                  : _cycles(s.holdCycles, s.holdClock, s.holdHz),
              s.resets,
            ],
        ],
      ),
    );
    final hard = [
      for (final m in facts.masters)
        if (m.hardReset) m.name,
    ];
    if (hard.isNotEmpty) {
      final who = hard.length == 1
          ? 'The master ${hard.single} takes'
          : 'The masters ${hard.join(', ')} take';
      b.writeln(
        _p(
          '$who the hard reset: the reset pin and the power-on reset only. '
          'A guard between each port and the fabric answers the accesses in '
          'flight with an error when the fabric resets.',
        ),
      );
    }

    final inputClock = p.inputHz == 0
        ? 'The input clock clk runs. The generator does not know its rate.'
        : 'The input clock clk runs at ${_mhz(p.inputHz)}.';
    final start = p.porCycles > 0
        ? 'The power-on reset holds every reset for '
              '${_cycles(p.porCycles, 'clk', p.inputHz)} after the FPGA '
              'configuration ends. Time 0 is the end of configuration.'
              '${p.resetPort == 'reset_n' ? ' A low reset_n pin holds the same resets, and the times start at its release.' : ''}'
        : p.resetPort.isEmpty
        ? 'The SoC has no reset input.'
        : 'The ${p.resetPort} port holds every reset while it is high. '
              'Time 0 is its release.';
    final hardSync =
        'The hard reset on clk releases ${p.hardSyncStages} cycles of clk '
        'after that, through ${p.hardSyncStages} flops.';
    final waits = [
      for (final r in p.domains)
        if (r.lock != null || r.timerCycles > 0)
          '${r.domain} waits for ${_wait(r, p.inputHz)}.',
    ];
    final soft = p.softReleaseNs != null
        ? ' The soft reset of the reset controller ends at '
              '${_ns(p.softReleaseNs!)}, and the domain resets wait for it.'
        : p.softLatestNs != null
        ? ' The soft reset of the reset controller ends at most at '
              '${_ns(p.softLatestNs!)}, and the domain resets wait for it.'
        : p.domains.any((r) => r.softReset)
        ? ' The domain resets wait for the soft reset of the reset '
              'controller, whose end is not known.'
        : '';
    final stages = {for (final r in p.domains) r.syncStages}.toList()..sort();
    final synced = stages.where((s) => s > 0).toList();
    final syncText = p.domains.isEmpty
        ? 'The SoC has no clock domains, so the logic takes the input reset.'
        : synced.isEmpty
        ? 'Each domain takes the input reset with no synchronizer.'
        : 'Each domain reset asserts at once and releases through '
              '${synced.join(' or ')} flops on the domain '
              'clock. The release table gives the order.$soft'
              '${stages.contains(0) ? ' A domain with no synchronizer takes the input reset as it is.' : ''}';
    final memory = p.memories.isEmpty
        ? 'No memory controller has a calibration or an init step.'
        : [for (final m in p.memories) '${m.device}: ${m.text}'].join(' ');
    final harts = facts.harts.isEmpty
        ? 'The SoC has no harts.'
        : 'Each hart leaves reset when the reset of its master releases, '
              'and fetches from its reset vector. The hart table gives them.';
    b.writeln('#heading(level: 3, numbering: none, "Power-up order")');
    final steps = [
      inputClock,
      '$start $hardSync',
      if (waits.isEmpty)
        'No domain waits for a PLL lock or a lock timer.'
      else
        waits.join(' '),
      syncText,
      memory,
      harts,
    ];
    b.writeln('#enum(${steps.map(_c).join(', ')})');

    List<String> row(HarborDocDomainReset r) => [
      r.frequency == 0 ? r.domain : '${r.domain}, ${_mhz(r.frequency)}',
      '${_wait(r, p.inputHz)}${r.softReset ? ', then the soft reset' : ''}',
      r.syncStages == 0 ? 'none' : _cycles(r.syncStages, r.domain, r.frequency),
      r.releaseNs != null
          ? _ns(r.releaseNs!)
          : r.latestNs != null
          ? 'at most ${_ns(r.latestNs!)}'
          : 'not known',
    ];
    final known = [
      for (final r in p.domains)
        if (r.releaseNs != null) r,
    ];
    final open = [
      for (final r in p.domains)
        if (r.releaseNs == null) r,
    ];
    if (known.isNotEmpty) {
      b.writeln('#heading(level: 3, numbering: none, "Domain reset release")');
      b.writeln(
        _grid(
          ['Order', 'Domain', 'Waits for', 'Sync', 'Release'],
          [
            for (final (i, r) in known.indexed) ['${i + 1}', ...row(r)],
          ],
          wide: 2,
        ),
      );
    }
    if (open.isNotEmpty) {
      b.writeln(
        '#heading(level: 3, numbering: none, "Domain resets after a PLL lock")',
      );
      b.writeln(
        _p(
          'These resets wait for a PLL lock, directly or through the soft '
          'reset, and the generator does not know the lock time. Their order '
          'is not known.',
        ),
      );
      b.writeln(
        _grid(
          ['Domain', 'Waits for', 'Sync', 'Release'],
          [for (final r in open) row(r)],
          wide: 1,
        ),
      );
    }

    if (p.memories.isNotEmpty) {
      b.writeln(
        '#heading(level: 3, numbering: none, "Memory calibration and init")',
      );
      b.writeln(
        _grid(
          ['Device', 'Domain', 'Step', 'Wait', 'Description'],
          [
            for (final m in p.memories)
              [
                m.device,
                m.domain,
                m.step,
                m.waitCycles == 0
                    ? '-'
                    : m.waitHz == 0
                    ? '${m.waitCycles} cycles'
                    : '${m.waitCycles} cycles (${_ns(m.waitCycles * 1e9 / m.waitHz)})',
                m.text,
              ],
          ],
        ),
      );
    }

    if (facts.harts.isNotEmpty) {
      b.writeln('#heading(level: 3, numbering: none, "Harts")');
      b.writeln(
        _grid(
          ['Hart', 'Domain', 'Master', 'Reset', 'Reset vector'],
          [
            for (final h in facts.harts)
              () {
                final mi = _masterOf(h);
                final m = mi == null ? null : facts.masters[mi];
                return [
                  '${h.id}',
                  h.domain.isEmpty ? '-' : _hartClock(h),
                  m?.name ?? '-',
                  m == null ? '-' : (m.hardReset ? 'hard' : 'system'),
                  h.resetVector == null
                      ? 'set by the core'
                      : _hex(h.resetVector!, 8),
                ];
              }(),
          ],
        ),
      );
    }
    return b.toString();
  }

  String _section(HarborDocSection s) {
    final b = StringBuffer(_head(s.title));
    b.writeln(_p(s.text));
    if (s.rows.isNotEmpty) {
      b.writeln(
        '#info-table(${_list([for (final r in s.rows) '(${_s(r.$1)}, ${_c(r.$2)})'])})',
      );
    }
    return b.toString();
  }

  String _pinout() {
    final head = _head('Pinout');
    if (facts.pads.isEmpty) {
      return '$head${_p('The target has no pin map.')}\n${_statusPorts()}';
    }
    final rows = [
      for (final p in facts.pads)
        _pad(p, [p.function, p.note].where((s) => s.isNotEmpty).join('. ')),
    ];
    return '$head#pin-table(${_list(rows)})\n${_statusPorts()}';
  }

  String _statusPorts() {
    if (facts.statusPorts.isEmpty) return '';
    final rows = [
      for (final MapEntry(key: name, value: width) in facts.statusPorts.entries)
        '(raw(${_s(name)}), ${_s('$width')})',
    ];
    return '#heading(level: 2, "Status ports")\n'
        '${_p('Status ports are outputs of the SoC module, such as error '
        'counts. On an FPGA, a status port with no pin is not a port of the '
        'top and synthesis removes it. In a simulation and on an ASIC it '
        'stays a port of the core, and the pad ring gives it no pad.')}\n'
        '#grid-table(columns: (auto, 1fr), header: ("Port", "Bits"), '
        'rows: ${_list(rows)})\n';
  }
}
