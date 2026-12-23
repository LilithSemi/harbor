import 'dart:async';
import 'dart:isolate';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../../util/eth_mac_bench.dart';

typedef R = HarborEthReg;

/// Frames that come out of the RX FIFO: the bytes and the last status.
typedef _Out = ({List<int> bytes, int status, Set<int> pads});

/// Sends [frames] into an RX FIFO with `head_pad` at [pads] for each frame,
/// and reads them back.
Future<List<_Out>> _fifoPad(List<List<int>> frames, List<bool> pads) async {
  final rxClk = SimpleClockGenerator(8).clk;
  final sysClk = SimpleClockGenerator(10).clk;
  final rxReset = Logic();
  final sysReset = Logic();
  final inValid = Logic();
  final inData = Logic(width: 8);
  final inLast = Logic();
  final inStatus = Logic(width: 8);
  final rReady = Logic();
  final pad = Logic();
  final dut = HarborEthRxFrameFifo(
    rxClk,
    rxReset,
    sysClk,
    sysReset,
    bytes: 2048,
    inValid: inValid,
    inData: inData,
    inLast: inLast,
    inStatus: inStatus,
    rReady: rReady,
    headPad: pad,
  );
  await dut.build();
  expect(dut.definitionName, 'HarborEthRxFrameFifo_2048_p');
  for (final l in [inValid, inData, inLast, inStatus, rReady, pad]) {
    l.inject(0);
  }
  rxReset.inject(1);
  sysReset.inject(1);
  Simulator.setMaxSimTime(1 << 40);
  unawaited(Simulator.run());
  for (var i = 0; i < 6; i++) {
    await sysClk.nextPosedge;
  }
  rxReset.inject(0);
  sysReset.inject(0);
  for (var i = 0; i < 10; i++) {
    await sysClk.nextPosedge;
  }

  final out = <_Out>[];
  var cur = <int>[];
  var curPads = <int>{};
  sysClk.negedge.listen((_) {
    rReady.put(1);
    if (!dut.rValid.value.toBool()) return;
    final w = dut.rData.value.toInt();
    final last = dut.rLast.value.toBool();
    final st = dut.rStatus.value.toInt();
    curPads.add(st >> 7);
    final b = dut.rBytes.value.toInt();
    final n = last && b != 0 ? b : 4;
    for (var k = 0; k < n; k++) {
      cur.add(w >> (8 * k) & 0xff);
    }
    if (last) {
      out.add((bytes: cur, status: st, pads: curPads));
      cur = [];
      curPads = {};
    }
  });

  for (var f = 0; f < frames.length; f++) {
    // The pad bit changes between frames.
    await rxClk.nextNegedge;
    pad.put(pads[f]);
    for (var i = 0; i < 6; i++) {
      await rxClk.nextNegedge;
    }
    for (var i = 0; i < frames[f].length; i++) {
      final last = i == frames[f].length - 1;
      inValid.put(1);
      inData.put(frames[f][i]);
      inLast.put(last);
      inStatus.put(last ? 0x10 : 0);
      // A change in the frame has no effect on it.
      if (i == 3) pad.put(!pads[f]);
      await rxClk.nextNegedge;
    }
    inValid.put(0);
    inLast.put(0);
  }
  for (var i = 0; i < 200 && out.length < frames.length; i++) {
    await sysClk.nextPosedge;
  }
  await Simulator.endSimulation();
  await Simulator.simulationEnded;
  return out;
}

Future<void> _ctrlPad(bool built) async {
  final config = HarborEthernetConfig(phy: HarborEthPhy.mii, rxHeadPad: built);
  final b = await EthMacBench.start(
    config: config,
    link: EthLink.mii100,
    loopback: false,
  );
  check(await b.read(R.hwCaps) >> 11 & 1, built ? 1 : 0, reason: 'HW_CAPS');
  check(await b.read(R.ctrl) >> 9 & 1, 0, reason: 'rx_pad resets to 0');
  await b.write(R.ctrl, 0x200);
  check(await b.read(R.ctrl), 0x40 | (built ? 0x200 : 0), reason: 'rx_pad');
  await b.write(R.ctrl, 0x0, sel: 0x1);
  check(await b.read(R.ctrl) >> 9 & 1, built ? 1 : 0, reason: 'byte 1');
  await b.write(R.ctrl, 0x0);
  check(await b.read(R.ctrl) >> 9 & 1, 0);
  await b.finish();
}

void main() {
  group('rx head pad', () {
    tearDown(Simulator.reset);

    test('the RX FIFO puts 2 bytes of 0 before a padded frame', () async {
      final frames = [
        for (final n in [6, 7, 8, 9, 64, 61])
          [for (var i = 0; i < n; i++) (n * 7 + i * 13) & 0xff],
      ];
      final pads = [true, true, false, true, false, true];
      final out = await _fifoPad(frames, pads);
      expect(out, hasLength(frames.length));
      for (var f = 0; f < frames.length; f++) {
        final want = [
          if (pads[f]) ...[0, 0],
          ...frames[f],
        ];
        expect(out[f].bytes, want, reason: 'frame $f bytes');
        expect(out[f].pads, {pads[f] ? 1 : 0}, reason: 'frame $f pad bit');
        expect(out[f].status & 0x7f, 0x10, reason: 'frame $f status');
      }
    });

    test('with the option off nothing new is built', () async {
      for (final pad in [false, true]) {
        final c = HarborEthernetConfig(phy: HarborEthPhy.mii, rxHeadPad: pad);
        expect(c.hwCaps >> 11 & 1, pad ? 1 : 0);
        final m = HarborEthernetMac(
          baseAddress: 0,
          config: c,
          fabricKind: HarborFabricKind.wishbone,
          target: const HarborSimTarget(),
          phyResetHoldMs: 0,
        );
        await m.build();
        expect(
          m.definitionName.contains('_c${c.hwCaps.toRadixString(16)}'),
          isTrue,
        );
        final fifo = _all(m).whereType<HarborEthRxFrameFifo>().single;
        expect(fifo.definitionName.endsWith('_p'), pad);
        expect(fifo.inputs.containsKey('head_pad'), pad);
        final dma = _all(m).whereType<HarborEthDmaRx>().single;
        expect(dma.definitionName.endsWith('_p'), pad);
      }
    });
  });

  test(
    'CTRL rx_pad and HW_CAPS bit 11',
    () => Isolate.run(() => _ctrlPad(true)),
  );
  test(
    'CTRL rx_pad reads 0 when it is not built',
    () => Isolate.run(() => _ctrlPad(false)),
  );
}

Iterable<Module> _all(Module m) sync* {
  for (final s in m.subModules) {
    yield s;
    yield* _all(s);
  }
}
