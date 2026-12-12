import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

const _s7 = HarborFpgaTarget.spartan7(device: 's50', package: 'csga324');
const _b18 = XilinxBramCell.ramb18;
const _b36 = XilinxBramCell.ramb36;

void _expectPlan(
  XilinxBramPlan plan, {
  required XilinxBramCell cell,
  required int portWidth,
  required int wide,
  int deep = 1,
  int? luts,
}) {
  expect(plan.shape.cell, cell, reason: '$plan');
  expect(plan.shape.portWidth, portWidth, reason: '$plan');
  expect(plan.widthTiles, wide, reason: '$plan');
  expect(plan.depthTiles, deep, reason: '$plan');
  if (luts != null) expect(plan.luts, luts, reason: '$plan');
}

/// Writes every entry, then a strobed pass with [byteWrite], then reads
/// every entry on every read port.
Future<void> _fill(HarborRegisterFile rf) async {
  final clk = SimpleClockGenerator(10).clk;
  Logic pin(String n) {
    final l = Logic(name: n, width: rf.input(n).width)..inject(0);
    rf.input(n).srcConnection! <= l;
    return l;
  }

  rf.input('clk').srcConnection! <= clk;
  final reset = pin('reset')..inject(1);
  final en = pin('wr_en');
  final addr = pin('wr_addr');
  final data = pin('wr_data');
  final strb = rf.byteWrite ? pin('wr_strb') : null;
  final rd = [for (var r = 0; r < rf.numReadPorts; r++) pin('rd${r}_addr')];
  await rf.build();

  final width = rf.dataWidth;
  final mask = (BigInt.one << width) - BigInt.one;
  BigInt value(int a, int salt) {
    var v = BigInt.zero;
    for (var i = 0; i < width; i += 16) {
      v |= BigInt.from((a * 0x9e37 + salt * 0x7f4a + i * 0x3c6f) & 0xffff) << i;
    }
    return v & mask;
  }

  final model = <BigInt>[];
  Simulator.setMaxSimTime(1 << 40);
  unawaited(Simulator.run());
  await clk.nextNegedge;
  await clk.nextNegedge;
  reset.inject(0);
  en.inject(1);
  strb?.inject((1 << strb.width) - 1);
  for (var a = 0; a < rf.numEntries; a++) {
    addr.inject(a);
    data.inject(LogicValue.ofBigInt(value(a, 1), width));
    model.add(value(a, 1));
    await clk.nextNegedge;
  }
  if (strb != null) {
    for (var a = 0; a < rf.numEntries; a++) {
      final s = (a * 5 + 1) & ((1 << strb.width) - 1);
      final v = value(a, 2);
      addr.inject(a);
      data.inject(LogicValue.ofBigInt(v, width));
      strb.inject(s);
      var m = model[a];
      for (var b = 0; b < strb.width; b++) {
        if ((s >> b) & 1 == 0) continue;
        final byte = BigInt.from(0xff) << (b * 8);
        m = (m & ~byte) | (v & byte);
      }
      model[a] = m;
      await clk.nextNegedge;
    }
  }
  en.inject(0);
  for (var a = 0; a < rf.numEntries; a++) {
    for (var r = 0; r < rd.length; r++) {
      rd[r].inject((a + r) % rf.numEntries);
    }
    await clk.nextNegedge;
    for (var r = 0; r < rd.length; r++) {
      final got = rf.readData(r).value;
      final want = model[(a + r) % rf.numEntries];
      if (!got.isValid || got.toBigInt() != want) {
        fail(
          '${rf.definitionName} port $r entry ${(a + r) % rf.numEntries}: '
          '$got, want ${want.toRadixString(16)}',
        );
      }
    }
  }
  await Simulator.endSimulation();
}

void main() {
  tearDown(Simulator.reset);

  group('chooser', () {
    test('512x17 tags fit one RAMB18E1', () {
      final plan = xilinxBramPlan(depth: 512, width: 17);
      _expectPlan(plan, cell: _b18, portWidth: 36, wide: 1, luts: 0);
      expect(plan.halves, 1);
    });

    test('8192x32 is 8 RAMB36E1 at 8Kx4 with no mux', () {
      final plan = xilinxBramPlan(depth: 8192, width: 32);
      _expectPlan(plan, cell: _b36, portWidth: 4, wide: 8, luts: 0);
      expect(plan.blocks, 8);
    });

    test('256x32 1W3R is one RAMB18E1 for each read port', () {
      final plan = xilinxBramPlan(depth: 256, width: 32, readPorts: 3);
      _expectPlan(plan, cell: _b18, portWidth: 36, wide: 1);
      expect(plan.blocks, 3);
      expect(plan.halves, 3);
    });

    test('1024x256 byte write is 8 RAMB36E1 x36', () {
      final plan = xilinxBramPlan(depth: 1024, width: 256, byteWrite: true);
      _expectPlan(plan, cell: _b36, portWidth: 36, wide: 8, luts: 0);
    });

    test('4096x64 is 8 RAMB36E1 x9 with no mux', () {
      for (final byteWrite in [false, true]) {
        final plan = xilinxBramPlan(
          depth: 4096,
          width: 64,
          byteWrite: byteWrite,
        );
        _expectPlan(plan, cell: _b36, portWidth: 9, wide: 8, luts: 0);
      }
    });

    test('L1 data and tag shapes', () {
      for (final (depth, width, byteWrite, cell, portWidth, wide) in [
        // 16 KiB of 64-bit words, I and D.
        (2048, 64, false, _b36, 18, 4),
        (2048, 64, true, _b36, 18, 4),
        // 4 KiB of 64-bit words.
        (512, 64, false, _b36, 72, 1),
        (512, 64, true, _b36, 72, 1),
        // 16 KiB and 4 KiB of 32-bit words.
        (4096, 32, false, _b36, 9, 4),
        (1024, 32, true, _b36, 36, 1),
        // Tags: 512 lines of 50 bits, 256 lines of 16 or 17, 128 of 27.
        (512, 50, false, _b36, 72, 1),
        (256, 17, false, _b18, 36, 1),
        (128, 27, false, _b18, 36, 1),
      ]) {
        _expectPlan(
          xilinxBramPlan(depth: depth, width: width, byteWrite: byteWrite),
          cell: cell,
          portWidth: portWidth,
          wide: wide,
          luts: 0,
        );
      }
    });

    test('RAMB18E1 beats RAMB36E1', () {
      // One RAMB18E1 at 8Kx2 instead of one RAMB36E1.
      final narrow = xilinxBramPlan(depth: 8192, width: 2);
      _expectPlan(narrow, cell: _b18, portWidth: 2, wide: 1);
      expect(narrow.halves, 1);
      // Three RAMB18E1 x18 instead of two RAMB36E1 x36.
      final wide = xilinxBramPlan(depth: 1024, width: 48);
      _expectPlan(wide, cell: _b18, portWidth: 18, wide: 3);
      expect(wide.halves, 3);
    });

    test('byte write uses the narrow shapes', () {
      for (final (depth, width, portWidth, wide) in [
        (8192, 32, 4, 8),
        (8192, 64, 4, 16),
        (16384, 32, 2, 16),
        (8192, 8, 4, 2),
      ]) {
        final plan = xilinxBramPlan(
          depth: depth,
          width: width,
          byteWrite: true,
        );
        _expectPlan(
          plan,
          cell: _b36,
          portWidth: portWidth,
          wide: wide,
          luts: 0,
        );
      }
    });

    test('byte write needs whole bytes', () {
      expect(
        () => xilinxBramPlan(depth: 512, width: 12, byteWrite: true),
        throwsArgumentError,
      );
    });

    test('a plan covers the array and no shape costs less', () {
      for (final depth in [1, 32, 512, 513, 1024, 3000, 8192, 40000]) {
        for (final width in [1, 3, 8, 17, 32, 48, 64, 72, 256]) {
          final plan = xilinxBramPlan(depth: depth, width: width);
          final s = plan.shape;
          expect(plan.widthTiles * s.dataBits, greaterThanOrEqualTo(width));
          expect(plan.depthTiles * s.depth, greaterThanOrEqualTo(depth));
          expect(plan.widthTiles * s.dataBits - width, lessThan(s.dataBits));
          for (final o in xilinxBramShapes) {
            final halves =
                ((width + o.dataBits - 1) ~/ o.dataBits) *
                ((depth + o.depth - 1) >> o.depthBits) *
                o.halves;
            expect(halves, greaterThanOrEqualTo(plan.halves));
          }
        }
      }
    });
  });

  group('register file', () {
    for (final (depth, width, byteWrite, reads, cell, portWidth) in [
      (32768, 8, false, 1, _b36, 1),
      (16384, 16, false, 1, _b36, 2),
      (8192, 32, false, 1, _b36, 4),
      (4096, 16, true, 1, _b36, 9),
      (8192, 32, true, 1, _b36, 4),
      (16384, 16, true, 1, _b36, 2),
      (16384, 9, false, 1, _b18, 1),
      (8192, 18, false, 1, _b18, 2),
      (4096, 12, false, 2, _b18, 4),
      (2048, 8, true, 1, _b18, 9),
      (1024, 16, true, 2, _b18, 18),
      (512, 24, true, 1, _b18, 36),
      (512, 96, true, 1, _b18, 36),
      (512, 128, true, 1, _b36, 72),
    ]) {
      final name =
          '${depth}x$width${byteWrite ? ' byte write' : ''} '
          '$reads read${reads > 1 ? 's' : ''}';
      test('$name writes and reads every entry', () async {
        final rf = HarborRegisterFile(
          numEntries: depth,
          dataWidth: width,
          numReadPorts: reads,
          byteWrite: byteWrite,
          reservedZero: false,
          resetEntries: false,
          target: _s7,
        );
        final plan = xilinxBramPlan(
          depth: depth,
          width: width,
          readPorts: reads,
          byteWrite: byteWrite,
        );
        expect(plan.shape.cell, cell);
        expect(plan.shape.portWidth, portWidth);
        await _fill(rf);
        final cells = rf.subModules.where(
          (m) => m is XilinxRamb18e1 || m is XilinxRamb36e1,
        );
        expect(cells, hasLength(plan.blocks));
        expect(
          cells.every(
            (m) => cell == _b18 ? m is XilinxRamb18e1 : m is XilinxRamb36e1,
          ),
          isTrue,
        );
        final sv = rf.dumpSystemVerilog();
        expect(
          sv,
          contains(
            plan.shape.sdp
                ? '.READ_WIDTH_A($portWidth)'
                : '.READ_WIDTH_B($portWidth)',
          ),
        );
      });
    }
  });
}
