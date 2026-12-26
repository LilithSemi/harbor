import 'dart:async';
import 'dart:isolate';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../../util/eth_mac_bench.dart';
import '../../util/eth_packets.dart';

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

  group('rx checksum', () {
    tearDown(Simulator.reset);

    for (final (pad, gaps) in [(false, false), (true, false), (true, true)]) {
      final tag = '${pad ? 'pad' : 'no pad'}${gaps ? ', gaps' : ''}';
      test('known packets, $tag', () async {
        final cases = _packets();
        final got = await _runCsum(
          [for (final c in cases) c.$2],
          pad: pad,
          gaps: gaps,
        );
        for (var i = 0; i < cases.length; i++) {
          expect(got[i], cases[i].$3, reason: cases[i].$1);
        }
      });
    }

    final tcp4 = ethFrame(
      0x0800,
      ethIpv4(6, ethL4(6, ethIp4A, ethIp4B, ethPayload(90))),
    );
    final udp6 = ethFrame(
      0x86dd,
      ethIpv6(17, ethL4(17, ethIp6A, ethIp6B, ethPayload(30))),
    );
    final udp4Tag = ethFrame(
      0x0800,
      ethIpv4(17, ethL4(17, ethIp4A, ethIp4B, ethPayload(12))),
      vlan: true,
    );
    // The frame ends in the IPv4 header.
    final short = tcp4.sublist(0, 26);

    for (final pad in [false, true]) {
      final tag = pad ? 'pad' : 'no pad';
      List<_Beat> w(List<int> f) => _words(f, pad: pad);
      List<_Beat> gap(int n) => [for (var i = 0; i < n; i++) _idle];

      test(
        'back to back frames with gaps of 0, 1 and 2 cycles, $tag',
        () async {
          final got = await _csumStream([
            ...w(tcp4),
            ...w(udp6),
            ...gap(1),
            ...w(udp4Tag),
            ...gap(2),
            ...w(short),
            ...w(tcp4),
            ...w(tcp4),
          ], pad: pad);
          expect(got, [
            (_ok, _ok),
            (_nc, _ok),
            (_ok, _ok),
            (_nc, _nc),
            (_ok, _ok),
            (_ok, _ok),
          ]);
        },
      );

      test('a reset in a frame, then a good frame, $tag', () async {
        final got = await _csumStream([
          ...w(udp6).sublist(0, 5),
          _resetBeat,
          ...gap(2),
          ...w(tcp4),
        ], pad: pad);
        expect(got, [(_ok, _ok)]);
      });

      test('an abort word ends a frame, $tag', () async {
        final got = await _csumStream([
          ...w(tcp4).sublist(0, 6),
          _abortBeat,
          ...w(udp6),
        ], pad: pad);
        expect(got, [(_nc, _nc), (_nc, _ok)]);
      });
    }

    test('the reference checksum gives the known IPv4 header', () {
      expect(
        ethChecksum([
          0x45, 0x00, 0x00, 0x73, 0x00, 0x00, 0x40, 0x00, 0x40, 0x11, 0, 0, //
          0xc0, 0xa8, 0x00, 0x01, 0xc0, 0xa8, 0x00, 0xc7,
        ]),
        0xb861,
      );
    });

    test('with the option off nothing new is built', () async {
      for (final on in [false, true]) {
        final c = HarborEthernetConfig(phy: HarborEthPhy.mii, rxChecksum: on);
        expect(c.hwCaps >> 7 & 1, on ? 1 : 0);
        final m = HarborEthernetMac(
          baseAddress: 0,
          config: c,
          fabricKind: HarborFabricKind.wishbone,
          target: const HarborSimTarget(),
          phyResetHoldMs: 0,
        );
        await m.build();
        expect(_all(m).whereType<HarborEthRxCsum>(), hasLength(on ? 1 : 0));
        final dma = _all(m).whereType<HarborEthDmaRx>().single;
        expect(dma.definitionName.endsWith('_k'), on);
      }
    });

    test(
      'TX checksum offload is not built yet',
      () => expect(
        () => HarborEthernetConfig(phy: HarborEthPhy.mii, txChecksum: true),
        throwsArgumentError,
      ),
    );
  });
}

Iterable<Module> _all(Module m) sync* {
  for (final s in m.subModules) {
    yield s;
    yield* _all(s);
  }
}

/// Runs [frames] through a checksum check, word by word, and gives the
/// status pairs (ip, l4) for each.
Future<List<(int, int)>> _runCsum(
  List<List<int>> frames, {
  bool pad = false,
  bool gaps = false,
}) async {
  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic();
  final fire = Logic();
  final data = Logic(width: 32);
  final bytes = Logic(width: 2);
  final last = Logic();
  final status = Logic(width: 8);
  final dut = HarborEthRxCsum(
    clk,
    reset,
    fire: fire,
    data: data,
    bytes: bytes,
    last: last,
    status: status,
    pad: pad,
  );
  await dut.build();
  for (final l in [fire, data, bytes, last, status]) {
    l.inject(0);
  }
  reset.inject(1);
  Simulator.setMaxSimTime(1 << 40);
  unawaited(Simulator.run());
  for (var i = 0; i < 3; i++) {
    await clk.nextPosedge;
  }
  reset.inject(0);
  final out = <(int, int)>[];
  var n = 0;
  for (final f0 in frames) {
    final f = [
      if (pad) ...[0, 0],
      ...f0,
    ];
    final words = (f.length + 3) ~/ 4;
    for (var w = 0; w < words; w++) {
      await clk.nextNegedge;
      if (gaps && (n++ % 3 == 1)) {
        fire.put(0);
        await clk.nextNegedge;
      }
      var v = 0;
      for (var k = 0; k < 4 && 4 * w + k < f.length; k++) {
        v |= f[4 * w + k] << (8 * k);
      }
      final isLast = w == words - 1;
      fire.put(1);
      data.put(v);
      last.put(isLast);
      bytes.put(isLast ? f.length % 4 : 0);
      status.put(pad ? harborEthRxStatusPad : 0);
    }
    await clk.nextNegedge;
    fire.put(0);
    await clk.nextPosedge;
    while (dut.busy.value.toBool()) {
      await clk.nextPosedge;
    }
    out.add((dut.ipStatus.value.toInt(), dut.l4Status.value.toInt()));
  }
  await Simulator.endSimulation();
  await Simulator.simulationEnded;
  return out;
}

const _nc = HarborEthRxCsum.notChecked;
const _ok = HarborEthRxCsum.ok;
const _bad = HarborEthRxCsum.bad;

/// Known packets and the (ip, l4) status for each.
List<(String, List<int>, (int, int))> _packets() {
  List<int> tcp4(List<int> p, {int fix = 0}) =>
      ethL4(6, ethIp4A, ethIp4B, p, fix: fix);
  List<int> udp4(List<int> p, {bool zero = false, int fix = 0}) =>
      ethL4(17, ethIp4A, ethIp4B, p, zero: zero, fix: fix);
  List<int> tcp6(List<int> p) => ethL4(6, ethIp6A, ethIp6B, p);
  List<int> udp6(List<int> p, {bool zero = false}) =>
      ethL4(17, ethIp6A, ethIp6B, p, zero: zero);
  // IPv4 header from RFC 1071 style examples: 45 00 00 73 ... b8 61. The
  // UDP checksum is 0, so only the header is checked.
  const known = [
    0x45,
    0x00,
    0x00,
    0x73,
    0x00,
    0x00,
    0x40,
    0x00,
    0x40,
    0x11,
    0xb8,
    0x61,
    0xc0,
    0xa8,
    0x00,
    0x01,
    0xc0,
    0xa8,
    0x00,
    0xc7,
  ];
  final knownUdp = [
    0x12,
    0x34,
    0x00,
    0x35,
    0x00,
    0x5f,
    0x00,
    0x00,
    for (var i = 0; i < 0x73 - 28; i++) i,
  ];
  return [
    (
      'ipv4 tcp',
      ethFrame(0x0800, ethIpv4(6, tcp4(ethPayload(100)))),
      (_ok, _ok),
    ),
    (
      'ipv4 udp',
      ethFrame(0x0800, ethIpv4(17, udp4(ethPayload(40)))),
      (_ok, _ok),
    ),
    (
      'ipv4 udp, checksum 0',
      ethFrame(0x0800, ethIpv4(17, udp4(ethPayload(40), zero: true))),
      (_ok, _nc),
    ),
    (
      'known ipv4 header',
      ethFrame(0x0800, [...known, ...knownUdp]),
      (_ok, _nc),
    ),
    (
      'ipv6 tcp',
      ethFrame(0x86dd, ethIpv6(6, tcp6(ethPayload(200)))),
      (_nc, _ok),
    ),
    (
      'ipv6 udp',
      ethFrame(0x86dd, ethIpv6(17, udp6(ethPayload(17)))),
      (_nc, _ok),
    ),
    (
      'ipv6 udp, checksum 0',
      ethFrame(0x86dd, ethIpv6(17, udp6(ethPayload(17), zero: true))),
      (_nc, _bad),
    ),
    (
      'vlan ipv4 tcp',
      ethFrame(0x0800, ethIpv4(6, tcp4(ethPayload(64))), vlan: true),
      (_ok, _ok),
    ),
    (
      'vlan ipv6 udp',
      ethFrame(0x86dd, ethIpv6(17, udp6(ethPayload(9))), vlan: true),
      (_nc, _ok),
    ),
    (
      'ipv4 more fragments',
      ethFrame(0x0800, ethIpv4(6, tcp4(ethPayload(64)), fragment: 0x2000)),
      (_ok, _nc),
    ),
    (
      'ipv4 fragment offset',
      ethFrame(0x0800, ethIpv4(17, udp4(ethPayload(64)), fragment: 0x00b9)),
      (_ok, _nc),
    ),
    (
      'ipv4 tcp, bad l4',
      ethFrame(0x0800, ethIpv4(6, tcp4(ethPayload(100), fix: 0x0100))),
      (_ok, _bad),
    ),
    (
      'ipv4 udp, bad l4',
      ethFrame(0x0800, ethIpv4(17, udp4(ethPayload(30), fix: 0x8000))),
      (_ok, _bad),
    ),
    (
      'ipv4 bad header',
      ethFrame(0x0800, ethIpv4(6, tcp4(ethPayload(100)), fix: 0x0001)),
      (_bad, _nc),
    ),
    (
      'ipv4 options',
      ethFrame(0x0800, ethIpv4(6, tcp4(ethPayload(77)), options: 3)),
      (_ok, _ok),
    ),
    (
      'ipv4 tcp, odd length',
      ethFrame(0x0800, ethIpv4(6, tcp4(ethPayload(33)))),
      (_ok, _ok),
    ),
    (
      'short udp in a padded frame',
      ethFrame(0x0800, ethIpv4(17, udp4(ethPayload(3)))),
      (_ok, _ok),
    ),
    ('ipv4 icmp', ethFrame(0x0800, ethIpv4(1, ethPayload(40))), (_ok, _nc)),
    (
      'ipv4 longer than the frame',
      ethFrame(0x0800, ethIpv4(6, tcp4(ethPayload(40)), extraLen: 100)),
      (_ok, _nc),
    ),
    (
      'ipv6 extension header',
      ethFrame(0x86dd, ethIpv6(0, ethPayload(40))),
      (_nc, _nc),
    ),
    ('arp', ethFrame(0x0806, ethPayload(28)), (_nc, _nc)),
    (
      'max frame tcp',
      ethFrame(0x0800, ethIpv4(6, tcp4(ethPayload(1460)))),
      (_ok, _ok),
    ),
  ];
}

/// One cycle of a checksum stream: a word, a reset, or nothing.
typedef _Beat = ({
  bool valid,
  int data,
  int bytes,
  bool last,
  int status,
  bool reset,
});

const _idle = (
  valid: false,
  data: 0,
  bytes: 0,
  last: false,
  status: 0,
  reset: false,
);
const _resetBeat = (
  valid: false,
  data: 0,
  bytes: 0,
  last: false,
  status: 0,
  reset: true,
);
const _abortBeat = (
  valid: true,
  data: 0,
  bytes: 0,
  last: true,
  status: harborEthRxStatusCut,
  reset: false,
);

/// The words of [f0] as the FIFO gives them.
List<_Beat> _words(List<int> f0, {bool pad = false}) {
  final f = [
    if (pad) ...[0, 0],
    ...f0,
  ];
  final n = (f.length + 3) ~/ 4;
  return [
    for (var w = 0; w < n; w++)
      (
        valid: true,
        data: [
          for (var k = 0; k < 4 && 4 * w + k < f.length; k++)
            f[4 * w + k] << (8 * k),
        ].fold(0, (a, b) => a | b),
        bytes: w == n - 1 ? f.length % 4 : 0,
        last: w == n - 1,
        status: pad ? harborEthRxStatusPad : 0,
        reset: false,
      ),
  ];
}

/// Plays [beats], one for each cycle, and gives the (ip, l4) status of
/// each frame end, read 5 cycles after its last word.
Future<List<(int, int)>> _csumStream(
  List<_Beat> beats, {
  bool pad = false,
}) async {
  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic();
  final fire = Logic();
  final data = Logic(width: 32);
  final bytes = Logic(width: 2);
  final last = Logic();
  final status = Logic(width: 8);
  final dut = HarborEthRxCsum(
    clk,
    reset,
    fire: fire,
    data: data,
    bytes: bytes,
    last: last,
    status: status,
    pad: pad,
  );
  await dut.build();
  for (final l in [fire, data, bytes, last, status]) {
    l.inject(0);
  }
  reset.inject(1);
  Simulator.setMaxSimTime(1 << 40);
  unawaited(Simulator.run());
  for (var i = 0; i < 3; i++) {
    await clk.nextPosedge;
  }
  final all = [...beats, for (var i = 0; i < 8; i++) _idle];
  final reads = {
    for (var i = 0; i < beats.length; i++)
      if (beats[i].last) i + 5,
  };
  final out = <(int, int)>[];
  for (var i = 0; i < all.length; i++) {
    await clk.nextNegedge;
    if (reads.contains(i)) {
      out.add((dut.ipStatus.value.toInt(), dut.l4Status.value.toInt()));
    }
    final b = all[i];
    reset.put(b.reset);
    fire.put(b.valid);
    data.put(b.data);
    bytes.put(b.bytes);
    last.put(b.last);
    status.put(b.status);
  }
  await Simulator.endSimulation();
  await Simulator.simulationEnded;
  return out;
}
