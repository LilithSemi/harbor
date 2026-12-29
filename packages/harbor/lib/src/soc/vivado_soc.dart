part of 'harbor_soc.dart';

/// Clock and clock domain crossing constraints of a Vivado build.
extension HarborSoCVivado on HarborSoC {
  /// The lines that [HarborSoC.generateAll] adds to the XDC of a Vivado
  /// target, after the pin and device lines.
  ///
  /// [providedClocks] are the clock nets that peripherals report, with their
  /// rates in MHz. Vivado derives the clock of a net that an MMCM, a PLL or a
  /// BUFR makes from a timed input. Every other net gets a `create_clock`: on
  /// the output pin of the cell that drives it when that cell is a source
  /// such as a transceiver, else on the net.
  List<String> _vivadoConstraints(
    Map<String, double> providedClocks,
    String clockPort,
    Map<String, String> rtl,
  ) {
    final cdc = _vivadoCdcDelays(providedClocks, rtl);
    return [
      ..._vivadoCreateClocks(providedClocks),
      ..._vivadoJtagClocks(),
      ..._vivadoDomainDelays(clockPort, cdc.covered),
      ...cdc.lines,
    ];
  }

  static final _vivadoSyncName = RegExp(
    r'_sync_?\d+$|(^|_)sync\d*$|^sync_stage_\d+$|_tck\d+$|RstSync$|LockSync$|reset2?x?_pipe$',
  );

  // The reset chain of the SoC IDELAYCTRL. Vivado copies the cell into each
  // clock region with delay lines, and a DONT_TOUCH on the RST net stops it
  // from connecting RST of the copies (Place 30-1113).
  static final _vivadoIdelayRstChain = RegExp(
    '^${HarborIdelayCtrlUser.rstPort}_sync_\\d+\$',
  );

  /// Puts `(* ASYNC_REG = "TRUE" *)` and `(* DONT_TOUCH = "TRUE" *)` on each
  /// flop of [sv] that has a synchronizer name, or that the module marked
  /// with [harborMarkSync] under a name of [marked]. Vivado then keeps the
  /// stages and their names, and does not pack them into a shift register.
  /// The IDELAYCTRL reset chain gets ASYNC_REG only.
  String _vivadoAsyncReg(String sv, Set<String> marked) => sv.replaceAllMapped(
    RegExp(r'^(\s*)logic(\s+\[[^\]]*\])?\s+(\w+)\s*;', multiLine: true),
    (m) {
      final flop = m.group(3)!;
      if (!(_vivadoSyncName.hasMatch(flop) || marked.contains(flop)) ||
          !RegExp('\\b$flop\\s*<=').hasMatch(sv)) {
        return m.group(0)!;
      }
      final keep = _vivadoIdelayRstChain.hasMatch(flop)
          ? ''
          : '(* DONT_TOUCH = "TRUE" *) ';
      return '${m.group(1)}(* ASYNC_REG = "TRUE" *) $keep'
          'logic${m.group(2) ?? ''} $flop;';
    },
  );

  /// The names of the flops that the modules marked with [harborMarkSync],
  /// for each module definition.
  Map<String, Set<String>> _vivadoSyncMarks() {
    final out = <String, Set<String>>{};
    void walk(Module m) {
      for (final s in m.signals) {
        if (harborIsSyncFlop(s) && s.name.isNotEmpty) {
          out.putIfAbsent(m.definitionName, () => {}).add(s.name);
        }
      }
      m.subModules.forEach(walk);
    }

    walk(this);
    return out;
  }

  /// The instance paths of the registered reset branches, each with a closing
  /// slash, and the number of flops in all of them.
  ({List<String> paths, int count}) _vivadoResetBranches() {
    final paths = <String>[];
    var count = 0;
    void walk(Module m, String path) {
      if (m is HarborRegisteredResetBranch) {
        paths.add(path);
        count += m.copies;
      }
      for (final c in m.subModules) {
        walk(c, '$path${c.uniqueInstanceName}/');
      }
    }

    for (final c in subModules) {
      walk(c, '${c.uniqueInstanceName}/');
    }
    return (paths: paths, count: count);
  }

  /// The cell filter that matches the flops of every registered reset branch.
  String _vivadoResetBranchCells(List<String> paths) {
    final names = [
      for (final p in paths) ...['${p}reset_q*_reg*', '*/${p}reset_q*_reg*'],
    ];
    return 'REF_NAME =~ FD* && (${names.map((n) => 'NAME =~ $n').join(' || ')})';
  }

  static const _vivadoCdcSources = {
    'HarborCdcFifo': ['wr_ptr_gray', 'rd_ptr_gray'],
    'HarborWaistCdcFifo': ['wr_ptr_gray', 'rd_ptr_gray'],
    'HarborCdcHandshake': ['src_req', 'data_reg', 'dst_ack'],
  };

  /// Puts `(* DONT_TOUCH = "TRUE" *)` on the source flops that the delay lines
  /// of the CDC module [definition] name, so that their names stay.
  String _vivadoCdcKeep(String sv, String definition) {
    if (definition.startsWith('HarborWaistCdcRam')) {
      return sv.replaceFirstMapped(
        RegExp(r'^([ \t]*)(logic\s+\[[^\]]*\]\s+mem\s)', multiLine: true),
        (m) =>
            '${m.group(1)}(* ram_style = "distributed" *)\n'
            '${m.group(1)}${m.group(2)}',
      );
    }
    final stems = _vivadoCdcSources.entries
        .where((e) => definition.startsWith(e.key))
        .expand((e) => e.value)
        .toSet();
    if (stems.isEmpty) return sv;
    return sv.replaceAllMapped(
      RegExp(r'^(\s*)logic(\s+\[[^\]]*\])?\s+(\w+)\s*;', multiLine: true),
      (m) => stems.contains(m.group(3))
          ? '${m.group(1)}(* DONT_TOUCH = "TRUE" *) '
                'logic${m.group(2) ?? ''} ${m.group(3)};'
          : m.group(0)!,
    );
  }

  /// Puts `(* DONT_TOUCH = "TRUE" *)` on each flop of [sv], so that Vivado
  /// keeps each one as its own cell.
  String _vivadoDontTouch(String sv) => sv.replaceAllMapped(
    RegExp(r'^(\s*)logic(\s+\[[^\]]*\])?\s+(\w+)\s*;', multiLine: true),
    (m) {
      final flop = m.group(3)!;
      if (!RegExp('\\b$flop\\s*<=').hasMatch(sv)) return m.group(0)!;
      return '${m.group(1)}(* DONT_TOUCH = "TRUE" *) '
          'logic${m.group(2) ?? ''} $flop;';
    },
  );

  /// Splits the XDC of a Vivado build in two. The first part has the pin,
  /// IO and port clock lines that `read_xdc` takes before `synth_design`. The
  /// second part has every line that names a cell, a pin or a net, and the
  /// lines that use a clock made by one of those. It is read after
  /// `synth_design`, when the cells exist.
  ({String pre, String timing}) _vivadoSplitXdc(String xdc) {
    final lines = xdc.split('\n');
    final namedCell = RegExp(r'get_(cells|pins|nets)');
    final defines = RegExp(r'^create(_generated)?_clock\b.*?-name (\S+)');
    final timing = <int>{
      for (var i = 0; i < lines.length; i++)
        if (!lines[i].startsWith('#') && namedCell.hasMatch(lines[i])) i,
    };
    var grew = true;
    while (grew) {
      grew = false;
      final clocks = {
        for (final i in timing)
          if (defines.firstMatch(lines[i]) case final m?) m.group(2)!,
      };
      for (var i = 0; i < lines.length; i++) {
        if (timing.contains(i) || lines[i].startsWith('#')) continue;
        final uses = RegExp(r'-clock (\S+)').firstMatch(lines[i])?.group(1);
        if (uses != null && clocks.contains(uses)) {
          timing.add(i);
          grew = true;
        }
      }
    }
    final pre = StringBuffer();
    final late = StringBuffer();
    for (var i = 0; i < lines.length; i++) {
      if (i == lines.length - 1 && lines[i].isEmpty) continue;
      final sink = lines[i].startsWith('#')
          ? [pre, late]
          : [if (timing.contains(i)) late else pre];
      for (final b in sink) {
        b.writeln(lines[i]);
      }
    }
    return (pre: pre.toString(), timing: late.toString());
  }

  /// The instance path of [target] below the SoC, with `/` after each name,
  /// or null when it is not in the hierarchy.
  String? _vivadoPathOf(Module target) {
    String? find(Module m, String path) {
      if (identical(m, target)) return path;
      for (final c in m.subModules) {
        final found = find(c, '$path${c.uniqueInstanceName}/');
        if (found != null) return found;
      }
      return null;
    }

    return find(this, '');
  }

  /// The signal at the dotted instance path [path], or null.
  Logic? _vivadoSignalAt(String path) {
    final names = path.split('.');
    Module m = this;
    for (final n in names.take(names.length - 1)) {
      final next = m.subModules.where((c) => c.uniqueInstanceName == n);
      if (next.isEmpty) return null;
      m = next.first;
    }
    final found = m.signals.where((s) => s.name == names.last);
    return found.isEmpty ? null : found.first;
  }

  /// Follows [clk] back through wires, clock buffers and the cells that make
  /// a derived clock. The result has the first signal with no driver, and
  /// whether the way went through a PLL, MMCM or BUFR.
  ({Logic root, bool throughCell}) _vivadoClockRoot(Logic clk) {
    var x = clk;
    var through = false;
    final seen = <Logic>{};
    while (seen.add(x)) {
      if (_vivadoIsBoardClock(x)) break;
      final m = x.parentModule;
      final isOutput = m != null && identical(m.outputs[x.name], x);
      if (isOutput && (m is XilinxPlle2Adv || m is XilinxMmcme2Adv)) {
        through = true;
        x = m.input('CLKIN1');
        continue;
      }
      if (isOutput && m is XilinxBufr) {
        through = true;
        x = m.input('I');
        continue;
      }
      if (isOutput && m is XilinxBufgctrl) {
        x = m.input('I0');
        continue;
      }
      final b = HarborSoC._bufferOf(x);
      final next = b != null ? b.clockBufferInput : x.srcConnection;
      if (next == null) break;
      x = next;
    }
    return (root: x, throughCell: through);
  }

  bool _vivadoIsTopInput(Logic x) =>
      inputs.values.any((i) => identical(i, x)) || _vivadoIsBoardClock(x);

  bool _vivadoIsBoardClock(Logic x) =>
      identical(x, _boardClk) ||
      (_sharedOscillator != null && identical(x, _sharedOscillator));

  /// The pin path of [root] when it is the output of a cell that makes a
  /// clock from nothing in the SoC, such as a transceiver. Null otherwise.
  String? _vivadoSourcePin(Logic root) {
    final owner = root.parentModule;
    if (owner is! BridgeModule ||
        identical(owner, this) ||
        root.srcConnection != null ||
        !owner.outputs.containsKey(root.name)) {
      return null;
    }
    final path = _vivadoPathOf(owner);
    return path == null ? null : '$path${root.name}';
  }

  /// A `create_clock` on the TCK pin of each BSCANE2, at 1 MHz, the
  /// adapter speed of the generated OpenOCD config.
  List<String> _vivadoJtagClocks() {
    final period = 1e6 / 1000;
    final lines = <String>[];
    void walk(Module m, String path) {
      if (m is XilinxBscane2) {
        lines.add(
          'create_clock -name ${path.replaceAll('/', '_')}tck '
          '-period ${period.toStringAsFixed(3)} [get_pins ${path}TCK]',
        );
      }
      for (final c in m.subModules) {
        walk(c, '$path${c.uniqueInstanceName}/');
      }
    }

    for (final c in subModules) {
      walk(c, '${c.uniqueInstanceName}/');
    }
    return lines;
  }

  /// The `create_clock` lines for the provided clock nets.
  List<String> _vivadoCreateClocks(Map<String, double> provided) {
    final roots = <String, ({Logic root, bool throughCell})>{};
    final pins = <String, double>{};
    for (final e in provided.entries) {
      final sig = _vivadoSignalAt(e.key);
      if (sig == null) continue;
      final r = _vivadoClockRoot(sig);
      roots[e.key] = r;
      final pin = _vivadoSourcePin(r.root);
      if (!r.throughCell && pin != null) pins[pin] = e.value;
    }
    final lines = [
      for (final e in pins.entries)
        'create_clock -period ${(1000 / e.value).toStringAsFixed(3)} '
            '[get_pins ${e.key}]',
    ];
    for (final e in provided.entries) {
      final r = roots[e.key];
      if (r != null) {
        final pin = _vivadoSourcePin(r.root);
        final timed =
            _vivadoIsTopInput(r.root) || (pin != null && pins.containsKey(pin));
        if (r.throughCell ? timed : pin != null && pins.containsKey(pin)) {
          continue;
        }
      }
      lines.add(
        'create_clock -period ${(1000 / e.value).toStringAsFixed(3)} '
        '[get_nets ${e.key.replaceAll('.', '/')}]',
      );
    }
    return lines;
  }

  String _vivadoGroupOf(String domain) {
    final ratio = _clockRatios[domain];
    if (ratio != null) return _vivadoGroupOf(ratio.root);
    final aligned = _phaseAlignedRoots[domain];
    if (aligned != null) return aligned;
    final source = _netSourceOf(domain);
    return source == null ? domain : _vivadoGroupOf(source);
  }

  /// The Vivado clock object of domain [d]: the output pin of the cell that
  /// drives it, or the net when the SoC itself drives it.
  String _vivadoClockObject(HarborClockDomain d, String clockPort) {
    if (identical(d.clk, _boardClk)) {
      return '[get_clocks -of_objects [get_ports $clockPort]]';
    }
    final driver = d.clk.parentModule;
    final path = driver == null || identical(driver, this)
        ? null
        : _vivadoPathOf(driver);
    final object = path != null
        ? '[get_pins $path${d.clk.name}]'
        : '[get_nets ${(_domainClockNet[d.name] ?? d.clk.name).replaceAll('.', '/')}]';
    return '[get_clocks -of_objects $object]';
  }

  /// A `set_max_delay -datapath_only` in both directions between each pair of
  /// domains that are not related, at the shorter of the two periods. A pair
  /// in [covered] has CDC cells that carry their own delay lines. Related
  /// domains stay timed as one group.
  List<String> _vivadoDomainDelays(String clockPort, Set<String> covered) {
    final lines = <String>[];
    final domains = _clockDomains.values.toList();
    for (final a in domains) {
      for (final b in domains) {
        final ga = _vivadoGroupOf(a.name);
        final gb = _vivadoGroupOf(b.name);
        if (a.name == b.name || ga == gb || covered.contains('$ga>$gb')) {
          continue;
        }
        final period = [
          1e9 / realHzOf(a.name),
          1e9 / realHzOf(b.name),
        ].reduce((x, y) => x < y ? x : y);
        lines.add(
          'set_max_delay -datapath_only '
          '-from ${_vivadoClockObject(a, clockPort)} '
          '-to ${_vivadoClockObject(b, clockPort)} '
          '${period.toStringAsFixed(3)}',
        );
      }
    }
    return lines;
  }

  /// The period in ns of the clock that drives [clk], or null when no domain,
  /// DDR3 tree net or provided clock is on the way to the source.
  double? _vivadoPeriodNs(Logic clk, Map<Logic, double> provided) {
    Logic? x = clk;
    final seen = <Logic>{};
    while (x != null && seen.add(x)) {
      for (final d in _clockDomains.values) {
        if (identical(x, d.clk) || identical(x, d.bufferInput)) {
          return 1e9 / realHzOf(d.name);
        }
      }
      final ddr = ddr3ControllerClockHz[x];
      if (ddr != null) return 1e9 / ddr;
      final mhz = provided[x];
      if (mhz != null) return 1e3 / mhz;
      if (identical(x.parentModule, this)) {
        final net =
            _ddr3TreeClockMhz[x.name] ??
            _xilinxPllClockMhz[x.name] ??
            _alignedClockMhz[x.name];
        if (net != null) return 1e3 / net;
      }
      final b = HarborSoC._bufferOf(x);
      x = b != null ? b.clockBufferInput : x.srcConnection;
    }
    return null;
  }

  /// The flop cells of the instance at [path] with the names [stems].
  String _vivadoCells(String path, Iterable<String> stems) {
    final names = [
      for (final s in stems) ...['$path${s}_reg*', '*/$path${s}_reg*'],
    ];
    return '[get_cells -hierarchical -filter {REF_NAME =~ FD* && '
        '(${names.map((n) => 'NAME =~ $n').join(' || ')})}]';
  }

  /// The RAM cells of the instance at [path] in the submodule [name]. A RAM
  /// cell and its clock pin are not path startpoints, so a line starts at the
  /// write clock and goes through the output pins.
  String _vivadoRamCells(String path, String name) =>
      '[get_cells -quiet -hierarchical -filter {REF_NAME =~ RAM* '
      '&& (NAME =~ $path$name/* || NAME =~ */$path$name/*)}]';

  /// The clock object of the flops of the instance at [path] with the names
  /// [stems].
  String _vivadoClockOfCells(String path, List<String> stems) {
    final names = [
      for (final s in stems) ...['$path${s}_reg*/C', '*/$path${s}_reg*/C'],
    ];
    return '[get_clocks -of_objects [get_pins -hierarchical -filter '
        '{${names.map((n) => 'NAME =~ $n').join(' || ')}}]]';
  }

  static final _vivadoStage = RegExp(r'^(.*?)(?:_sync_?|_s|_tck)(\d+)$');

  static final _vivadoMarked = RegExp(
    r'\(\* ASYNC_REG = "TRUE" \*\)(?: \(\* DONT_TOUCH = "TRUE" \*\))? logic(?:\s+\[[^\]]*\])?\s+(\w+)\s*;',
  );

  /// The first stage of each synchronizer that [sv] marks with ASYNC_REG.
  List<String> _vivadoFirstStages(String sv) {
    final best = <String, ({int index, String name})>{};
    for (final m in _vivadoMarked.allMatches(sv)) {
      final name = m.group(1)!;
      final s = _vivadoStage.firstMatch(name);
      final stem = s?.group(1) ?? name;
      final index = s == null ? 0 : int.parse(s.group(2)!);
      final old = best[stem];
      if (old == null || index < old.index) {
        best[stem] = (index: index, name: name);
      }
    }
    // A flop that loads only constants has no data path to bound.
    bool constantOnly(String name) {
      final loads = RegExp('\\b$name\\s*<=\\s*([^;]+);').allMatches(sv);
      final constant = RegExp(r"^\d+'[bdh][0-9a-fA-F_]+$");
      return loads.isNotEmpty &&
          loads.every((l) => constant.hasMatch(l.group(1)!.trim()));
    }

    return [
      for (final b in best.values)
        if (!constantOnly(b.name)) b.name,
    ];
  }

  /// Whether [x] is a combinational function of top-level inputs only. A path
  /// from an input port has no clock startpoint, so a delay line from all
  /// clocks cannot apply to it.
  bool _vivadoFromPorts(Logic x) {
    final seen = <Logic>{};
    bool walk(Logic s) {
      if (!seen.add(s)) return true;
      if (_vivadoIsTopInput(s)) return true;
      final next = s.srcConnection;
      if (next != null) return walk(next);
      final m = s.parentModule;
      if (m is InlineSystemVerilog &&
          m.outputs.values.any((o) => identical(o, s))) {
        return m.inputs.isNotEmpty && m.inputs.values.every(walk);
      }
      return false;
    }

    return walk(x);
  }

  /// The synchronizer flops of [sv] that have an asynchronous set or clear.
  /// The reset value is the value that they load from the data input, so a
  /// recovery miss on the pin cannot make the output unstable.
  List<String> _vivadoAsyncPins(String sv) {
    final marked = {for (final m in _vivadoMarked.allMatches(sv)) m.group(1)!};
    final out = <String>{};
    for (final block in sv.split('always_ff').skip(1)) {
      if (!RegExp(r'^\s*@\([^)]*\sor\s+(?:pos|neg)edge').hasMatch(block)) {
        continue;
      }
      for (final m in RegExp(r'(\w+)\s*<=').allMatches(block)) {
        if (marked.contains(m.group(1))) out.add(m.group(1)!);
      }
    }
    return out.toList();
  }

  /// The delay lines of the clock domain crossing structures of the SoC, and
  /// the pairs of clock groups that they cover. Each crossing from a source
  /// flop to its first synchronizer stage gets a `set_max_delay
  /// -datapath_only` at the period of the destination clock, and a gray
  /// pointer gets a `set_bus_skew`. A clock with an unknown rate takes the
  /// shortest period of the SoC domains. [rtl] maps each module definition to
  /// its SystemVerilog.
  ({List<String> lines, Set<String> covered}) _vivadoCdcDelays(
    Map<String, double> providedClocks,
    Map<String, String> rtl,
  ) {
    final provided = <Logic, double>{};
    for (final e in providedClocks.entries) {
      final sig = _vivadoSignalAt(e.key);
      if (sig != null) provided[sig] = e.value;
    }
    final fpga = target;
    final domainNs = [
      for (final d in _clockDomains.values) 1e9 / realHzOf(d.name),
    ];
    final fastest = domainNs.isNotEmpty
        ? domainNs.reduce((x, y) => x < y ? x : y)
        : fpga is HarborFpgaTarget && fpga.frequency > 0
        ? 1e9 / fpga.frequency
        : null;
    if (fastest == null) return (lines: const [], covered: const {});
    double period(Logic clk) => _vivadoPeriodNs(clk, provided) ?? fastest;
    String ns(double v) => v.toStringAsFixed(3);
    // Synthesis removes the RAM of a queue with no load, such as the write
    // queues of a read-only port, so the line applies only to a RAM that
    // exists.
    String ramDelay(String ram, String to, double p) =>
        'if {[llength [set ram $ram]]} {'
        'set_max_delay -datapath_only -from [get_clocks -of_objects '
        '[get_pins -of_objects \$ram -filter {REF_PIN_NAME == WCLK}]] '
        '-through [get_pins -of_objects \$ram -filter {DIRECTION == OUT}] '
        '-to $to ${ns(p)}}';
    String delay(String? from, String? to, double p) =>
        'set_max_delay -datapath_only -from ${from ?? '[all_clocks]'}'
        '${to == null ? '' : ' -to $to'} ${ns(p)}';

    final lines = <String>[];
    final covered = <String>{};
    void cover(Module m, String a, String b) {
      final sa = _ddrClkSource(m.input(a));
      final sb = _ddrClkSource(m.input(b));
      if (sa is HarborClockDomain && sb is HarborClockDomain) {
        final ga = _vivadoGroupOf(sa.name);
        final gb = _vivadoGroupOf(sb.name);
        covered.addAll(['$ga>$gb', '$gb>$ga']);
      }
    }

    void gray(String path, String from, String to, double p) {
      final f = _vivadoCells(path, [from]);
      final t = _vivadoCells(path, [to]);
      lines
        ..add(delay(f, t, p))
        ..add('set_bus_skew -from $f -to $t ${ns(p)}');
    }

    final asyncPinNames = <String>[];
    void asyncReset(String path, String sv) {
      final stems = _vivadoAsyncPins(sv);
      if (stems.isEmpty) return;
      final names = [
        for (final s in stems)
          for (final pin in ['PRE', 'CLR']) ...[
            '$path${s}_reg*/$pin',
            '*/$path${s}_reg*/$pin',
          ],
      ];
      asyncPinNames.addAll(names);
      lines.add(
        'set_false_path -to [get_pins -hierarchical -filter '
        '{${names.map((n) => 'NAME =~ $n').join(' || ')}}]',
      );
    }

    void walkAsync(Module m, String path) {
      final own = rtl[m.definitionName];
      if (own != null) asyncReset(path, own);
      for (final c in m.subModules) {
        walkAsync(c, '$path${c.uniqueInstanceName}/');
      }
    }

    void walk(Module m, String path) {
      // The two inputs of a clock mux never run at the same time.
      if (m is XilinxBufgctrl) {
        lines.add(
          'set_clock_groups -physically_exclusive '
          '-group [get_clocks -of_objects [get_pins ${path}I0]] '
          '-group [get_clocks -of_objects [get_pins ${path}I1]]',
        );
        return;
      }
      final own = rtl[m.definitionName];
      if (own != null) asyncReset(path, own);
      if (m.definitionName.startsWith('HarborEth')) {
        for (final c in m.subModules) {
          walkAsync(c, '$path${c.uniqueInstanceName}/');
        }
        return;
      }
      if ((m is HarborCdcFifo && m.sramMacro == null) ||
          m is HarborWaistCdcFifo) {
        final rd = period(m.input('rd_clk'));
        final wr = period(m.input('wr_clk'));
        gray(path, 'wr_ptr_gray', 'wr_gray_sync0', rd);
        gray(path, 'rd_ptr_gray', 'rd_gray_sync0', wr);
        if (m is HarborCdcFifo && !m.usesBlockRam) {
          lines.add(delay(_vivadoCells(path, ['mem_*']), null, rd));
        }
        if (m is HarborWaistCdcFifo) {
          lines.add(
            ramDelay(
              _vivadoRamCells(path, 'mem'),
              _vivadoClockOfCells(path, ['rd_ptr']),
              rd,
            ),
          );
        }
        cover(m, 'rd_clk', 'wr_clk');
        return;
      }
      if (m is HarborCdcHandshake) {
        final src = period(m.input('src_clk'));
        final dst = period(m.input('dst_clk'));
        lines
          ..add(
            delay(
              _vivadoCells(path, ['src_req']),
              _vivadoCells(path, ['req_sync0']),
              dst,
            ),
          )
          ..add(delay(_vivadoCells(path, ['data_reg']), null, dst))
          ..add(
            delay(
              _vivadoCells(path, ['dst_ack']),
              _vivadoCells(path, ['ack_sync0']),
              src,
            ),
          );
        cover(m, 'src_clk', 'dst_clk');
        return;
      }
      if (m is HarborCdcSync) {
        if (_vivadoFromPorts(m.input('async_in'))) return;
        lines.add(
          delay(
            null,
            _vivadoCells(path, ['sync_stage_0']),
            period(m.input('dst_clk')),
          ),
        );
        return;
      }
      if (m is JtagBscanTunnel && m.inputs.containsKey('jtck')) {
        final root = _vivadoClockRoot(m.input('jtck')).root;
        final pin = _vivadoSourcePin(root);
        if (pin != null) {
          lines.add(
            'set_max_delay -datapath_only -from [get_pins $pin] '
            '-to ${_vivadoCells(path, ['jtck_sync'])} ${ns(period(m.input('clk')))}',
          );
        }
      }
      if (m is HarborQuasiStatic) {
        lines.add(
          delay(
            _vivadoCells(path, m.quasiStaticStems),
            _vivadoClockOfCells(path, m.quasiStaticSampleStems),
            period(m.input(m.quasiStaticClock)),
          ),
        );
      }
      final sv = rtl[m.definitionName];
      final stages = sv == null ? const <String>[] : _vivadoFirstStages(sv);
      if (stages.isNotEmpty) {
        final clocks = [
          for (final e in m.inputs.entries)
            if (RegExp(r'(^|_)clk$').hasMatch(e.key)) e.value,
        ];
        final known = [
          for (final c in clocks)
            if (_vivadoPeriodNs(c, provided) case final p?) p,
        ];
        final p = known.isEmpty
            ? fastest
            : known.reduce((x, y) => x < y ? x : y);
        lines.add(delay(null, _vivadoCells(path, stages), p));
      }
      for (final c in m.subModules) {
        walk(c, '$path${c.uniqueInstanceName}/');
      }
    }

    // A reset branch flop loads the value that its asynchronous set holds,
    // because its data input holds the set value while the set releases. One
    // line covers every branch, so a missing flop cannot fail the read.
    final branches = _vivadoResetBranches();
    if (branches.paths.isNotEmpty) {
      final names = [
        for (final p in branches.paths) ...[
          '${p}reset_q*_reg*/PRE',
          '*/${p}reset_q*_reg*/PRE',
        ],
      ];
      asyncPinNames.addAll(names);
      lines.add(
        'set_false_path -to [get_pins -hierarchical -filter '
        '{${names.map((n) => 'NAME =~ $n').join(' || ')}}]',
      );
    }

    final top = rtl[definitionName];
    if (top != null) asyncReset('', top);
    for (final c in subModules) {
      walk(c, '${c.uniqueInstanceName}/');
    }
    if (asyncPinNames.isNotEmpty) {
      final pins = asyncPinNames.map((n) => 'NAME =~ $n').join(' || ');
      // The sources are the startpoints in the fanin of the reset pins, as
      // the CDC report names them: flop clock pins, a hard block user clock
      // pin and input ports. One get call makes each object list, because a
      // waiver takes objects and not the names of a Tcl loop.
      lines.add(
        'set rstPins [get_pins -hierarchical -filter {$pins}]; '
        'set rstPorts {}; set rstNames {}; '
        'foreach p [all_fanin -startpoints_only -flat \$rstPins] {'
        'if {[llength [get_ports -quiet \$p]] > 0} {lappend rstPorts \$p} '
        'else {lappend rstNames \$p}}; '
        'set rstFrom [get_pins \$rstNames]; '
        'foreach id {CDC-7 CDC-10 CDC-11 CDC-12} {'
        'create_waiver -type CDC -id \$id -user harbor -description '
        '{An asynchronous reset input of a reset synchronizer. It only '
        'asserts, and the flops load the reset value, so its release is '
        'timed by the synchronizer.} -from \$rstFrom -to \$rstPins; '
        'if {[llength \$rstPorts] > 0} {'
        'create_waiver -type CDC -id \$id -user harbor -description '
        '{An input port that drives an asynchronous reset of a reset '
        'synchronizer.} -from [get_ports \$rstPorts] -to \$rstPins}}',
      );
    }
    return (lines: lines, covered: covered);
  }
}
