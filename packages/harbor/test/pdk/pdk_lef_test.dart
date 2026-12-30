// Checks the cell, pin, site and layer names of each PDK provider against the
// LEF files of the PDK. The PDK is not in CI, so each group skips when its PDK
// root is not set.
import 'dart:io';

import 'package:harbor/harbor.dart';
import 'package:test/test.dart';

/// The macros with their pin directions, the sites and the layers in the LEF
/// files of a PDK.
class _Lefs {
  final macros = <String, Map<String, String>>{};
  final sites = <String>{};
  final layers = <String>{};

  _Lefs(String libsRef) {
    final files = Directory(libsRef)
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.endsWith('.lef') || f.path.endsWith('.tlef'));
    for (final f in files) {
      String? macro;
      String? pin;
      for (final line in f.readAsLinesSync()) {
        final w = line.trim().split(RegExp(r'\s+'));
        if (w.length < 2) continue;
        final top = !line.startsWith(RegExp(r'\s'));
        if (w[0] == 'MACRO') {
          macro = w[1];
          macros.putIfAbsent(macro, () => {});
        } else if (w[0] == 'END' && w[1] == macro) {
          macro = null;
        } else if (macro != null && w[0] == 'PIN') {
          pin = w[1];
          macros[macro]![pin] = '';
        } else if (macro != null && pin != null && w[0] == 'DIRECTION') {
          macros[macro]![pin] = w[1];
        } else if (top && w[0] == 'SITE') {
          sites.add(w[1]);
        } else if (top && w[0] == 'LAYER') {
          layers.add(w[1]);
        }
      }
    }
  }

  Map<String, String> pins(String cell) {
    final p = macros[cell];
    expect(p, isNotNull, reason: 'no LEF macro $cell');
    return p!;
  }

  /// The bits of [pin] on [cell]: 1 for a scalar pin, the bus width for a bus.
  int width(String cell, String pin) {
    final p = pins(cell);
    if (p.containsKey(pin)) return 1;
    return p.keys.where((k) => k.startsWith('$pin[')).length;
  }

  void expectPin(String cell, String pin) =>
      expect(width(cell, pin), greaterThan(0), reason: '$cell has no pin $pin');

  /// Every input pin of [cell] is in [driven]. A bus counts as one pin.
  void expectInputsDriven(String cell, Iterable<String> driven) {
    final inputs = {
      for (final e in pins(cell).entries)
        if (e.value == 'INPUT') e.key.replaceFirst(RegExp(r'\[\d+\]$'), ''),
    };
    expect(driven.toSet(), containsAll(inputs), reason: '$cell inputs');
  }

  void expectMatch(String pattern) {
    final re = RegExp('^${pattern.replaceAll('*', '.*')}\$');
    expect(macros.keys.any(re.hasMatch), isTrue, reason: 'no cell $pattern');
  }
}

String? _root(String env, String dir) {
  final e = Platform.environment;
  final root =
      e[env] ?? (e['PDK_ROOT'] == null ? null : '${e['PDK_ROOT']}/$dir');
  return root != null && Directory('$root/libs.ref').existsSync() ? root : null;
}

void _expectFile(String path) =>
    expect(File(path).existsSync(), isTrue, reason: 'no file $path');

void _checkProvider(
  PdkProvider Function(String root) make,
  String env,
  String dir,
  String libCorner,
) {
  final root = _root(env, dir);
  final skip = root == null
      ? 'set $env (or PDK_ROOT) to a $dir install to check the LEF names'
      : false;
  late final PdkProvider pdk;
  late final _Lefs lefs;
  setUpAll(() {
    if (root == null) return;
    pdk = make(root);
    lefs = _Lefs('$root/libs.ref');
  });

  test('standard cell files, cells, pins, site and layers', () {
    final lib = pdk.standardCellLibrary;
    for (final path in [
      lib.libertyPath,
      lib.lefPath,
      lib.techLefPath!,
      lib.verilogPath!,
    ]) {
      _expectFile(path);
    }
    lefs.expectPin(lib.tieHighCell, lib.tieHighPin);
    lefs.expectPin(lib.tieLowCell, lib.tieLowPin);
    for (final cell in [
      ...lib.clockBufferCells,
      ...lib.fillCells,
      lib.antennaCell!,
      lib.tapCell!,
      lib.endcapCell!,
    ]) {
      lefs.pins(cell);
    }
    for (final pattern in [
      ...lib.decapCells,
      ...lib.synthDontUseCells,
      ...lib.pnrDontUseCells,
    ]) {
      lefs.expectMatch(pattern);
    }
    for (final pin in [...lib.powerPins, ...lib.groundPins]) {
      lefs.expectPin(lib.tieHighCell, pin);
    }
    expect(lefs.sites, contains(lib.siteName));
    final pdn = lib.pdn!;
    for (final layer in [
      lib.pinHorizontalLayer!,
      lib.pinVerticalLayer!,
      lib.wireRcLayer!,
      ...lib.signalRoutingLayers!.split('-'),
      ...lib.clockRoutingLayers!.split('-'),
      pdn.railLayer,
      for (final s in pdn.stripes) s.layer,
      ...pdk.sramPdnLayers,
    ]) {
      expect(lefs.layers, contains(layer));
    }
  }, skip: skip);

  test('every SRAM shape is a macro with the pins and bus widths', () {
    for (final s in pdk.sramMacroShapes) {
      final m = pdk.sramMacro(words: s.words, width: s.width)!;
      final cell = m.cell!;
      _expectFile(m.symbolPath);
      final corner = pdk.sramLibCorners?[libCorner] ?? libCorner;
      _expectFile(
        '${File(m.symbolPath).parent.parent.path}/lib/'
        '${pdk.sramLibertyFile(cell, corner)}',
      );
      final grain = m.params['writeMaskBits'] ?? s.width;
      final widths = {
        'addr': (s.words - 1).bitLength,
        'addr1': (s.words - 1).bitLength,
        'dataIn': s.width,
        'dataOut': s.width,
        'dataOut1': s.width,
        'writeMask': s.width ~/ grain,
      };
      for (final e in m.pinMapping.entries) {
        expect(
          lefs.width(cell, e.value),
          widths[e.key] ?? 1,
          reason: '$cell ${e.value}',
        );
      }
      expect(m.pinMapping.containsKey('chipSelect1'), s.readPort);
      for (final pin in [...pdk.sramPowerPins, ...pdk.sramGroundPins]) {
        lefs.expectPin(cell, pin);
      }
    }
  }, skip: skip);

  test('the IO and power pad cells have the mapped and tied pins', () {
    final io = pdk.ioCell(index: 0);
    _expectFile(io.symbolPath);
    final cell = io.cell!;
    final driven = [
      ...io.pinMapping.values,
      ...io.tieOffs.keys,
      ...io.selfTies.keys,
    ];
    for (final pin in [...driven, ...io.selfTies.values]) {
      lefs.expectPin(cell, pin);
    }
    for (final MapEntry(:key, :value) in io.tieOffs.entries) {
      expect(
        value,
        startsWith("${lefs.width(cell, key)}'b"),
        reason: '$cell $key',
      );
    }
    for (final pin in io.selfTies.values) {
      expect(lefs.pins(cell)[pin], 'OUTPUT', reason: '$cell $pin');
    }
    lefs.expectInputsDriven(cell, driven);
    for (final net in ['VDD', 'VSS']) {
      final pad = pdk.powerPad(net: net);
      if (pad == null) continue;
      _expectFile(pad.symbolPath);
      for (final pin in pad.pinMapping.values) {
        lefs.expectPin(pad.cell!, pin);
      }
    }
  }, skip: skip);

  test('the pad ring cells have the pins it ties or connects', () {
    final pads = pdk.padLibrary;
    if (pads == null) return;
    final ring = pdk.coreRing!;
    for (final e in pads.master.entries) {
      final cell = pads.cellName(e.key);
      final ties = pads.tieOffs[e.key] ?? const {};
      final signals = switch (e.key) {
        HarborPadKind.input ||
        HarborPadKind.clockInput => [pads.padPin, pads.inPin],
        HarborPadKind.output || HarborPadKind.bidir => [
          pads.padPin,
          pads.inPin,
          pads.outPin,
          pads.oePin,
        ],
        HarborPadKind.spare => [pads.padPin],
        HarborPadKind.analog => [pads.analogPin],
        _ => [...ring.padPowerPins, ...ring.padGroundPins],
      };
      for (final pin in [...signals, ...ties.keys]) {
        lefs.expectPin(cell, pin);
      }
      lefs.expectInputsDriven(cell, [...signals, ...ties.keys]);
      final optionPins = {
        for (final p in (pads.pullTieOffs[e.key] ?? const {}).values) ...p.keys,
        ...?pads.schmittTieOffs[e.key]?.keys,
      };
      for (final pin in optionPins) {
        lefs.expectPin(cell, pin);
      }
      final schmitt = pads.schmittMaster[e.key];
      if (schmitt != null) {
        final s = '${pads.libName}__$schmitt';
        for (final pin in [...signals, ...ties.keys, ...optionPins]) {
          lefs.expectPin(s, pin);
        }
      }
    }
    expect(lefs.layers, containsAll([...ring.layers, ring.padLayer]));
  }, skip: skip);
}

void main() {
  group('gf180mcuD LEFs', () {
    _checkProvider(
      (root) => Gf180mcuProvider(pdkRoot: root),
      'GF180MCU_PDK_ROOT',
      'gf180mcuD',
      'tt_025C_3v30',
    );
  });

  group('gf180mcuD 5 V LEFs', () {
    _checkProvider(
      (root) => Gf180mcuProvider(pdkRoot: root, voltage: Gf180mcuVoltage.v5_0),
      'GF180MCU_PDK_ROOT',
      'gf180mcuD',
      'tt_025C_5v00',
    );
  });

  group('sky130A LEFs', () {
    _checkProvider(
      (root) => Sky130Provider(pdkRoot: root),
      'SKY130_PDK_ROOT',
      'sky130A',
      'tt_025C_1v80',
    );
  });
}
