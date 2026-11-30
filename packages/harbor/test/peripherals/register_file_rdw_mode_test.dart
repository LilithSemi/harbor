import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

const _ecp5 = HarborFpgaTarget.ecp5(device: '25f', package: 'CABGA256');
const _ice40 = HarborFpgaTarget.ice40(device: 'up5k', package: 'sg48');
const _s7 = HarborFpgaTarget.spartan7(device: 's50', package: 'csga324');

const _wf = HarborReadDuringWrite.writeFirst;
const _rf = HarborReadDuringWrite.readFirst;
const _dc = HarborReadDuringWrite.dontCare;

int _fnv(String s) {
  var h = 0xcbf29ce484222325;
  for (final c in s.codeUnits) {
    h ^= c;
    h *= 0x100000001b3;
  }
  return h;
}

String _sv(Module m) => SystemVerilogService(m, register: false).allContents;

/// Flop bits that the module builds itself, without the sim bodies of the
/// block RAM cells.
int _flopBits(Module m) => m.subModules
    .whereType<Sequential>()
    .expand((s) => s.outputs.values)
    .fold(0, (n, o) => n + o.width);

/// One cycle on write port 0. Read port 0 reads entry 5, port 1 entry 6.
class _Cycle {
  final bool reset;
  final bool wrEn;
  final int wrAddr;
  final int wrData;
  final int? strb;

  const _Cycle({
    this.reset = false,
    this.wrEn = false,
    this.wrAddr = 0,
    this.wrData = 0,
    this.strb,
  });
}

int _pattern(int byte, int width) {
  var v = 0;
  for (var b = 0; b < width ~/ 8; b++) {
    v |= ((byte << 4) | (b & 0xf)) << (b * 8);
  }
  return v;
}

/// Returns the read data of each port for each cycle, aligned to the cycle
/// of the address.
Future<List<List<LogicValue>>> _trace(
  HarborRegisterFile rf,
  List<_Cycle> cycles,
) async {
  final clk = SimpleClockGenerator(10).clk;
  String wr(String s) => rf.numWritePorts == 1 ? 'wr_$s' : 'wr0_$s';
  Logic pin(String n) {
    final l = Logic(name: n, width: rf.input(n).width)..inject(0);
    rf.input(n).srcConnection! <= l;
    return l;
  }

  rf.input('clk').srcConnection! <= clk;
  final reset = pin('reset');
  final en = pin(wr('en'));
  final addr = pin(wr('addr'));
  final data = pin(wr('data'));
  final strb = rf.byteWrite ? pin('wr_strb') : null;
  for (var w = 1; w < rf.numWritePorts; w++) {
    pin('wr${w}_en');
    pin('wr${w}_addr');
    pin('wr${w}_data');
  }
  for (var r = 0; r < rf.numReadPorts; r++) {
    pin('rd${r}_addr').inject(5 + r);
  }
  await rf.build();
  final caps = [
    for (var r = 0; r < rf.numReadPorts; r++) Logic(width: rf.dataWidth),
  ];
  Sequential(clk, [
    for (var r = 0; r < rf.numReadPorts; r++) caps[r] < rf.readData(r),
  ]);

  void apply(_Cycle c) {
    reset.inject(c.reset ? 1 : 0);
    en.inject(c.wrEn ? 1 : 0);
    addr.inject(c.wrAddr);
    data.inject(c.wrData);
    strb?.inject(c.strb ?? (1 << strb.width) - 1);
  }

  apply(cycles.first);
  Simulator.setMaxSimTime(100000);
  unawaited(Simulator.run());
  final out = <List<LogicValue>>[];
  for (var i = 0; i < cycles.length + rf.readLatency; i++) {
    await clk.nextNegedge;
    out.add([for (final c in caps) c.value]);
    if (i + 1 < cycles.length) apply(cycles[i + 1]);
  }
  await Simulator.endSimulation();
  return out.skip(rf.readLatency).toList();
}

/// Checks [got] byte by byte. A null byte in [want] must be all X.
void _expectBytes(LogicValue got, List<int?> want, String reason) {
  for (var b = 0; b < want.length; b++) {
    final byte = got.getRange(b * 8, b * 8 + 8);
    if (want[b] == null) {
      expect(
        byte,
        LogicValue.filled(8, LogicValue.x),
        reason: '$reason byte $b',
      );
    } else {
      expect(byte.isValid, isTrue, reason: '$reason byte $b: $got');
      expect(byte.toInt(), want[b], reason: '$reason byte $b');
    }
  }
}

List<int?> _bytes(int v, int width) => [
  for (var b = 0; b < width ~/ 8; b++) (v >> (b * 8)) & 0xff,
];

/// Writes entry 5 and 6, then writes entry 5 while port 0 reads it, then a
/// partial write of byte 0 with [HarborRegisterFile.byteWrite].
Future<void> _check(HarborRegisterFile rf) async {
  final width = rf.dataWidth;
  final mode = rf.readDuringWrite;
  final a = _pattern(0xa, width);
  final b = _pattern(0xb, width);
  final c = _pattern(0xc, width);
  final d = _pattern(0xd, width);
  final cd = (c & ~0xff) | (d & 0xff);
  final cycles = [
    const _Cycle(reset: true),
    const _Cycle(reset: true),
    _Cycle(wrEn: true, wrAddr: 5, wrData: a),
    _Cycle(wrEn: true, wrAddr: 6, wrData: b),
    _Cycle(wrEn: true, wrAddr: 5, wrData: c),
    if (rf.byteWrite) ...[
      _Cycle(wrEn: true, wrAddr: 5, wrData: d, strb: 1),
      _Cycle(wrEn: true, wrAddr: 5, wrData: a, strb: 0),
    ],
    const _Cycle(),
  ];
  final got = await _trace(rf, cycles);
  // Don't-care gives X in the whole word, whatever the strobe.
  List<int?> collide(int oldValue, int newValue, int strb) => [
    for (var i = 0; i < width ~/ 8; i++)
      switch (mode) {
        _wf when (strb >> i) & 1 == 1 => _bytes(newValue, width)[i],
        _dc => null,
        _ => _bytes(oldValue, width)[i],
      },
  ];
  final all = (1 << (width ~/ 8)) - 1;
  final name = rf.definitionName;
  _expectBytes(got[2][0], collide(0, a, all), '$name new entry');
  _expectBytes(got[3][0], _bytes(a, width), '$name after write');
  if (rf.numReadPorts > 1) {
    _expectBytes(got[3][1], collide(0, b, all), '$name port 1');
  }
  _expectBytes(got[4][0], collide(a, c, all), '$name full write');
  if (rf.byteWrite) {
    _expectBytes(got[5][0], collide(c, d, 1), '$name byte write');
    _expectBytes(got[6][0], _bytes(cd, width), '$name empty strobe');
    _expectBytes(got[7][0], _bytes(cd, width), '$name after byte write');
  } else {
    _expectBytes(got[5][0], _bytes(c, width), '$name after full write');
  }
}

typedef _Shape = ({
  String name,
  HarborRegisterFile Function(HarborReadDuringWrite mode) build,
});

final _shapes = <_Shape>[
  (
    name: 'flop latency 0',
    build: (m) => HarborRegisterFile(readDuringWrite: m),
  ),
  (
    name: 'flop latency 1',
    build: (m) => HarborRegisterFile(readDuringWrite: m, forceReadLatency: 1),
  ),
  (
    name: 'flop latency 2',
    build: (m) => HarborRegisterFile(readDuringWrite: m, forceReadLatency: 2),
  ),
  (
    name: 'flop byte write',
    build: (m) => HarborRegisterFile(
      readDuringWrite: m,
      numReadPorts: 1,
      byteWrite: true,
      forceReadLatency: 1,
    ),
  ),
  (
    name: 'flop two banks',
    build: (m) =>
        HarborRegisterFile(readDuringWrite: m, numWritePorts: 2, numBanks: 2),
  ),
  (
    name: 'flop write buffer',
    build: (m) => HarborRegisterFile(
      readDuringWrite: m,
      numWritePorts: 2,
      writeBufferDepth: 1,
    ),
  ),
  (
    name: 'ECP5',
    build: (m) => HarborRegisterFile(readDuringWrite: m, target: _ecp5),
  ),
  (
    name: 'ECP5 byte write',
    build: (m) => HarborRegisterFile(
      readDuringWrite: m,
      numReadPorts: 1,
      byteWrite: true,
      target: _ecp5,
    ),
  ),
  (
    name: 'Xilinx RAMB18 SDP36',
    build: (m) => HarborRegisterFile(readDuringWrite: m, target: _s7),
  ),
  (
    name: 'Xilinx RAMB18 SDP36 byte write',
    build: (m) => HarborRegisterFile(
      readDuringWrite: m,
      numReadPorts: 1,
      byteWrite: true,
      target: _s7,
    ),
  ),
  (
    name: 'Xilinx SDP72',
    build: (m) =>
        HarborRegisterFile(readDuringWrite: m, dataWidth: 64, target: _s7),
  ),
  (
    name: 'Xilinx SDP72 byte write',
    build: (m) => HarborRegisterFile(
      readDuringWrite: m,
      dataWidth: 64,
      numReadPorts: 1,
      byteWrite: true,
      target: _s7,
    ),
  ),
  (
    name: 'Xilinx x18',
    build: (m) => HarborRegisterFile(
      readDuringWrite: m,
      numEntries: 2048,
      byteWrite: true,
      target: _s7,
    ),
  ),
  for (final (name, depth, width, byteWrite) in [
    ('x36', 1024, 32, false),
    ('x9 byte write', 4096, 16, true),
    ('x4 byte write', 8192, 32, true),
    ('x2 byte write', 16384, 16, true),
    ('x4', 8192, 32, false),
    ('x2', 16384, 16, false),
    ('x1', 32768, 8, false),
    ('RAMB18 x18 byte write', 1024, 16, true),
    ('RAMB18 x9 byte write', 2048, 8, true),
    ('RAMB18 x4', 4096, 12, false),
    ('RAMB18 x2', 8192, 18, false),
    ('RAMB18 x1', 16384, 9, false),
    ('RAMB18 SDP36 three bytes', 512, 24, true),
  ])
    (
      name: 'Xilinx $name',
      build: (m) => HarborRegisterFile(
        readDuringWrite: m,
        numEntries: depth,
        dataWidth: width,
        numReadPorts: depth > 4096 ? 1 : 2,
        byteWrite: byteWrite,
        target: _s7,
      ),
    ),
];

/// A HarborBram in a top module, so the test can drive its pins.
class _BramTop extends Module {
  late final HarborBram ram;

  _BramTop(
    HarborReadDuringWrite mode, {
    bool flops = false,
    bool z = false,
    Logic? clk,
  }) {
    clk = addInput('clk', clk ?? Logic());
    ram = HarborBram(
      clk,
      width: 16,
      depth: 8,
      wrEn: addInput('we', Logic()),
      wrAddr: addInput('wa', Logic(width: 3), width: 3),
      wrData: addInput('wd', Logic(width: 16), width: 16),
      rdAddr: addInput('ra', Logic(width: 3), width: 3),
      useFlops: flops,
      zeroInit: z,
      readDuringWrite: mode,
    );
    addOutput('q', width: 16) <= ram.rdData;
  }
}

void main() {
  tearDown(Simulator.reset);

  group('same-entry read and write', () {
    for (final shape in _shapes) {
      for (final mode in HarborReadDuringWrite.values) {
        if (shape.name.startsWith('ECP5') && mode == _rf) continue;
        test('${shape.name} ${mode.name}', () => _check(shape.build(mode)));
      }
    }
  });

  test('ECP5 refuses readFirst', () {
    expect(
      () => HarborRegisterFile(target: _ecp5, readDuringWrite: _rf),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          allOf(contains('readFirst'), contains('DP16KD')),
        ),
      ),
    );
  });

  group('SV', () {
    for (final shape in _shapes) {
      test('${shape.name} has no bypass without writeFirst', () async {
        final flops = <HarborReadDuringWrite, int>{};
        for (final mode in HarborReadDuringWrite.values) {
          if (shape.name.startsWith('ECP5') && mode == _rf) continue;
          final rf = shape.build(mode);
          await rf.build();
          final sv = _sv(rf);
          flops[mode] = _flopBits(rf);
          if (mode != _wf) {
            for (final net in ['rfRdwHit', 'rfRdwData', 'rfRdwStrb']) {
              expect(sv, isNot(contains(net)), reason: '${mode.name} $net');
            }
          }
          if (mode == _rf) expect(sv, isNot(contains('rfFlopRdw')));
          if (shape.name.startsWith('Xilinx')) {
            final cell = mode == _dc ? 'WRITE_FIRST' : 'READ_FIRST';
            expect(sv, contains('.WRITE_MODE_A("$cell")'));
            expect(
              sv,
              isNot(contains(mode == _dc ? '"READ_FIRST"' : '"WRITE_FIRST"')),
            );
          }
          await Simulator.reset();
        }
        if (flops.containsKey(_rf)) expect(flops[_dc], flops[_rf]);
        final bram =
            shape.name.startsWith('ECP5') || shape.name.startsWith('Xilinx');
        if (bram) expect(flops[_dc]! < flops[_wf]!, isTrue, reason: '$flops');
      });
    }

    test('iCE40 negedge read', () async {
      for (final mode in HarborReadDuringWrite.values) {
        final rf = HarborRegisterFile(target: _ice40, readDuringWrite: mode);
        await rf.build();
        final sv = _sv(rf);
        expect(sv.contains('rfRdwHit_0'), mode == _wf, reason: mode.name);
        expect(_flopBits(rf), 0, reason: mode.name);
        expect(sv.contains("'bx"), mode == _dc, reason: mode.name);
        await Simulator.reset();
      }
    });

    test('SDP72 shows the mode on both ports', () async {
      final rf = HarborRegisterFile(
        dataWidth: 64,
        target: _s7,
        readDuringWrite: _dc,
      );
      await rf.build();
      expect(_sv(rf), contains('.WRITE_MODE_B("WRITE_FIRST")'));
    });

    test('each mode has its own module name', () {
      final names = {
        for (final m in HarborReadDuringWrite.values)
          HarborRegisterFile(readDuringWrite: m).definitionName,
      };
      expect(names, hasLength(3));
    });

    test('Glacier shapes drop every bypass flop', () async {
      for (final (name, build, want)
          in <
            (String, HarborRegisterFile Function(HarborReadDuringWrite), int)
          >[
            (
              '256x32 1W3R',
              (m) => HarborRegisterFile(
                numEntries: 256,
                numReadPorts: 3,
                reservedZero: false,
                resetEntries: false,
                target: _s7,
                readDuringWrite: m,
              ),
              99,
            ),
            (
              '1024x256 byte write 1W1R',
              (m) => HarborRegisterFile(
                numEntries: 1024,
                dataWidth: 256,
                numReadPorts: 1,
                byteWrite: true,
                reservedZero: false,
                resetEntries: false,
                target: _s7,
                readDuringWrite: m,
              ),
              289,
            ),
          ]) {
        for (final mode in HarborReadDuringWrite.values) {
          final rf = build(mode);
          await rf.build();
          expect(
            _flopBits(rf),
            mode == _wf ? want : 0,
            reason: '$name ${mode.name}',
          );
          await Simulator.reset();
        }
      }
    });
  });

  group('writeFirst SV matches 56ac4b6d', () {
    final cases = <String, (HarborRegisterFile Function(), int)>{
      'flop': (HarborRegisterFile.new, -0x5e7269c8775ac65),
      'flop latency 1 byte write': (
        () => HarborRegisterFile(
          numReadPorts: 1,
          byteWrite: true,
          forceReadLatency: 1,
          reservedZero: false,
        ),
        0x5214b02d0ed2f33e,
      ),
      'ECP5': (() => HarborRegisterFile(target: _ecp5), 0x30a43f223c500ccd),
      'iCE40': (() => HarborRegisterFile(target: _ice40), -0xc30bbedd853909b),
      // The shape chooser moves this file from RAMB36E1 x36 to RAMB18E1 x36
      // SDP, so its hash is new.
      'Xilinx 256x32 3R': (
        () => HarborRegisterFile(
          numEntries: 256,
          numReadPorts: 3,
          reservedZero: false,
          resetEntries: false,
          target: _s7,
        ),
        -0x2a79dc2b38a0543f,
      ),
      'SDP72 byte write': (
        () => HarborRegisterFile(
          numEntries: 512,
          dataWidth: 64,
          numReadPorts: 1,
          byteWrite: true,
          reservedZero: false,
          resetEntries: false,
          target: _s7,
        ),
        0x31c19c0202f76cd2,
      ),
      'x18': (
        () => HarborRegisterFile(
          numEntries: 2048,
          dataWidth: 64,
          numReadPorts: 1,
          reservedZero: false,
          target: _s7,
        ),
        0x8c2d0f69ceaacd3,
      ),
      'write buffer': (
        () => HarborRegisterFile(
          numWritePorts: 2,
          numBanks: 2,
          writeBufferDepth: 1,
        ),
        0x76f3f8c11c172ac7,
      ),
      'two banks': (
        () => HarborRegisterFile(numWritePorts: 2, numBanks: 2),
        0x4b25134e96462cbe,
      ),
    };
    for (final e in cases.entries) {
      test(e.key, () async {
        final rf = e.value.$1();
        await rf.build();
        expect(_fnv(_sv(rf)), e.value.$2);
      });
    }
  });

  group('HarborBram', () {
    for (final (name, flops, z) in [
      ('flop body', false, false),
      ('zeroInit', false, true),
      ('useFlops', true, false),
    ]) {
      for (final mode in HarborReadDuringWrite.values) {
        test('$name ${mode.name}', () async {
          final clk = SimpleClockGenerator(10).clk;
          final top = _BramTop(mode, flops: flops, z: z, clk: clk);
          await top.build();
          Logic pin(String n, int v) => top.input(n).srcConnection!..inject(v);
          final we = pin('we', 0);
          final wa = pin('wa', 3);
          final wd = pin('wd', 0x1111);
          pin('ra', 3);
          Simulator.setMaxSimTime(10000);
          unawaited(Simulator.run());
          we.inject(1);
          await clk.nextNegedge;
          wd.inject(0x2222);
          await clk.nextNegedge;
          final q = top.output('q').value;
          switch (mode) {
            case _wf:
              expect(q.toInt(), 0x2222);
            case _rf:
              expect(q.toInt(), 0x1111);
            case _dc:
              expect(q, LogicValue.filled(16, LogicValue.x));
          }
          we.inject(0);
          wa.inject(0);
          await clk.nextNegedge;
          expect(top.output('q').value.toInt(), 0x2222);
          await Simulator.endSimulation();
        });
      }
    }

    test('default SV matches 56ac4b6d', () async {
      for (final (flops, z, want) in [
        (false, false, -0x151e36400fdbb6f0),
        (false, true, -0x312aeeff3c9edd98),
        (true, false, 0x6e57b89df3eac617),
      ]) {
        final top = _BramTop(_rf, flops: flops, z: z);
        await top.build();
        expect(_fnv(_sv(top)), want);
        await Simulator.reset();
      }
    });

    test('template per mode', () async {
      for (final mode in HarborReadDuringWrite.values) {
        final top = _BramTop(mode);
        await top.build();
        final sv = _sv(top);
        expect(
          sv,
          contains(switch (mode) {
            _wf => '? wr_data : mem[rd_addr];',
            _ => 'rd_data <= mem[rd_addr];',
          }),
        );
        expect(sv, isNot(contains("'x")));
        await Simulator.reset();
      }
    });
  });
}
