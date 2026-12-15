import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../util/reg_bus.dart';

const _innerIdcode = 0x10e31913;

/// Next state of the outer TAP for [tms].
int _next(int state, int tms) {
  final table = <int, List<int>>{
    jtagTapTlr: [jtagTapIdle, jtagTapTlr],
    jtagTapIdle: [jtagTapIdle, jtagTapSelDr],
    jtagTapSelDr: [jtagTapCapDr, jtagTapSelIr],
    jtagTapCapDr: [jtagTapShDr, jtagTapEx1Dr],
    jtagTapShDr: [jtagTapShDr, jtagTapEx1Dr],
    jtagTapEx1Dr: [jtagTapPauseDr, jtagTapUpdDr],
    jtagTapPauseDr: [jtagTapPauseDr, jtagTapEx2Dr],
    jtagTapEx2Dr: [jtagTapShDr, jtagTapUpdDr],
    jtagTapUpdDr: [jtagTapIdle, jtagTapSelDr],
    jtagTapSelIr: [jtagTapCapIr, jtagTapTlr],
  };
  return table[state]![tms];
}

/// Bit-bang model of the config JTAG user register. TCK is slower than the
/// system clock by [half] system clock cycles per level. The model of the hard
/// TAP samples `jtdo1` on the falling TCK edge, and the host reads that
/// sample on the next rising edge. The model of the hard TAP changes
/// `shiftuser` and `updateuser` at the rising TCK edge when [shiftAtRise] is
/// set, and while TCK is low otherwise.
class _Host {
  final Logic clk, jtck, jtms, jtdi, jshift, jupdate, usr1, jtdo1;
  final int half;
  final bool shiftAtRise;
  int tapTdo = 0;
  int unstable = 0;
  int tap = jtagTapTlr;

  _Host(
    this.clk,
    this.jtck,
    this.jtms,
    this.jtdi,
    this.jshift,
    this.jupdate,
    this.usr1,
    this.jtdo1,
    this.half,
    this.shiftAtRise,
  );

  Future<void> _wait(int n) async {
    for (var i = 0; i < n; i++) {
      await clk.nextPosedge;
    }
  }

  int get _tdo => jtdo1.value.isValid ? jtdo1.value.toInt() : 0;

  void _decode() {
    jshift.inject(tap == jtagTapShDr ? 1 : 0);
    jupdate.inject(tap == jtagTapUpdDr ? 1 : 0);
  }

  Future<int> pulse({required int tms, required int tdi, int user1 = 1}) async {
    usr1.inject(user1);
    jtms.inject(tms);
    jtdi.inject(tdi);
    await _wait(half);
    final seen = tapTdo;
    tap = _next(tap, tms);
    jtck.inject(1);
    if (shiftAtRise) _decode();
    await _wait(half - 1);
    final before = _tdo;
    await clk.nextPosedge;
    tapTdo = _tdo;
    if (before != tapTdo) unstable++;
    jtck.inject(0);
    if (!shiftAtRise) _decode();
    return seen;
  }

  /// Walks a scan from Run-Test/Idle and returns the TDO of each shifted bit.
  Future<List<int>> _scan(List<int> bits, {int user1 = 1}) async {
    await pulse(tms: 1, tdi: 0, user1: user1);
    await pulse(tms: 0, tdi: 0, user1: user1);
    await pulse(tms: 0, tdi: 0, user1: user1);
    final tdo = <int>[];
    for (var i = 0; i < bits.length; i++) {
      tdo.add(
        await pulse(
          tms: i == bits.length - 1 ? 1 : 0,
          tdi: bits[i],
          user1: user1,
        ),
      );
    }
    await pulse(tms: 1, tdi: 0, user1: user1);
    await pulse(tms: 0, tdi: 0, user1: user1);
    return tdo;
  }

  Future<int> tunnelScan(int sel, int n, int payload) async {
    final frame = [
      sel & 1,
      for (var i = 0; i < 7; i++) (n >> i) & 1,
      for (var i = 0; i < (sel == 1 ? n + 1 : n); i++) (payload >> i) & 1,
      0,
      0,
      0,
    ];
    final tdo = await _scan(frame);
    var captured = 0;
    for (var i = 8; i <= 8 + n && i < tdo.length; i++) {
      if (tdo[i] == 1) captured |= 1 << (i - 8);
    }
    return captured;
  }

  Future<void> innerIr(int ir) => tunnelScan(0, 5, ir);

  Future<int> innerDr(int n, int value) async =>
      (await tunnelScan(1, n, value) >> 1) & ((1 << n) - 1);

  Future<void> user0Scan(int bits) async {
    await _scan([for (var i = 0; i < bits; i++) i.isEven ? 1 : 0], user1: 0);
  }

  Future<void> idle(int n) async {
    for (var i = 0; i < n; i++) {
      await pulse(tms: 0, tdi: 0, user1: 0);
    }
  }

  Future<void> dmiWrite(int addr, int data) =>
      innerDr(41, (addr << 34) | ((data & 0xFFFFFFFF) << 2) | 2);

  Future<int> dmiRead(int addr) async {
    await innerDr(41, (addr << 34) | 1);
    return ((await innerDr(41, 0)) >> 2) & 0xFFFFFFFF;
  }
}

Future<_Host> _boot(int half, bool shiftAtRise) async {
  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic(name: 'reset');
  final por = Logic(name: 'por');
  final jtck = Logic(name: 'jtck');
  final jtms = Logic(name: 'jtms');
  final jtdi = Logic(name: 'jtdi');
  final jshift = Logic(name: 'jshift');
  final jupdate = Logic(name: 'jupdate');
  final usr1 = Logic(name: 'usr1');

  final tunnel = JtagBscanTunnel(sampledInner: true);
  tunnel.input('clk').srcConnection! <= clk;
  tunnel.input('reset').srcConnection! <= reset;
  tunnel.input('jtck').srcConnection! <= jtck;
  tunnel.input('jtms').srcConnection! <= jtms;
  tunnel.input('jtdi').srcConnection! <= jtdi;
  tunnel.input('jshift').srcConnection! <= jshift;
  tunnel.input('jupdate').srcConnection! <= jupdate;
  tunnel.input('jce1').srcConnection! <= usr1;
  tunnel.input('jrstn').srcConnection! <= Const(1);
  tunnel.input('por').srcConnection! <= por;

  final dtm = JtagDtm(idcode: _innerIdcode);
  dtm.input('clk').srcConnection! <= clk;
  dtm.input('reset').srcConnection! <= reset;
  dtm.input('tck_en').srcConnection! <= tunnel.output('inner_tck_en');
  dtm.input('tms').srcConnection! <= tunnel.output('inner_tms');
  dtm.input('tdi').srcConnection! <= tunnel.output('inner_tdi');
  dtm.input('trst_n').srcConnection! <= tunnel.output('inner_trst_n');
  tunnel.input('inner_tdo').srcConnection! <= dtm.tdo;

  final dm = HarborDebugModule(baseAddress: 0x0, hasSystemBusAccess: false);
  dm.port('dmi_addr').getsLogic(dtm.dmiReqAddr);
  dm.port('dmi_data_in').getsLogic(dtm.dmiReqData);
  dm.port('dmi_op').getsLogic(dtm.dmiReqOp);
  dm.port('dmi_valid').getsLogic(dtm.dmiReqValid);
  dtm.input('dmi_rsp_data').srcConnection! <= dm.output('dmi_data_out');
  dtm.input('dmi_rsp_op').srcConnection! <= dm.output('dmi_error');
  dm.port('hart0_running').getsLogic(Const(1));
  for (final n in ['halted', 'unavail', 'reg_ready']) {
    dm.port('hart0_$n').getsLogic(Const(0));
  }
  dm.port('hart0_reg_rdata').getsLogic(Const(0, width: 64));
  dm.input('clk').srcConnection! <= clk;
  dm.input('reset').srcConnection! <= reset;
  final bus = RegBus.attach(dm, clk, name: 'bus');

  await tunnel.build();
  await dtm.build();
  await dm.build();

  for (final l in [jtck, jtms, jtdi, jshift, jupdate, usr1]) {
    l.inject(0);
  }
  reset.inject(1);
  por.inject(1);
  bus.idle();
  Simulator.setMaxSimTime(2000000000);
  unawaited(Simulator.run());
  for (var i = 0; i < 4; i++) {
    await clk.nextPosedge;
  }
  reset.inject(0);
  por.inject(0);
  await clk.nextPosedge;
  final host = _Host(
    clk,
    jtck,
    jtms,
    jtdi,
    jshift,
    jupdate,
    usr1,
    tunnel.output('jtdo1'),
    half,
    shiftAtRise,
  );
  await host.pulse(tms: 0, tdi: 0);
  return host;
}

void main() {
  tearDown(() async {
    await Simulator.endSimulation();
    await Simulator.simulationEnded;
    await Simulator.reset();
  });

  // The safe limit is TCK at f_sys / 8, which is a level of 4 system clock
  // cycles. 8 is half of that speed. The hard TAP can change shiftuser at the
  // rising TCK edge or while TCK is low.
  for (final half in [4, 8])
    for (final atRise in [false, true]) {
      final when = atRise ? 'at the TCK rise' : 'while TCK is low';
      group('TCK level of $half cycles, shift changes $when', () {
        test('reads IDCODE and dtmcs through the tunnel', () async {
          final h = await _boot(half, atRise);
          expect(await h.innerDr(32, 0), _innerIdcode);
          await h.innerIr(0x10);
          expect(await h.innerDr(32, 0), 0x71);
          expect(h.unstable, 0);
        });

        test('reads dmstatus and a written dmcontrol over DMI', () async {
          final h = await _boot(half, atRise);
          await h.innerIr(0x11);
          expect(await h.dmiRead(0x11), 0xCA3);
          await h.dmiWrite(0x10, 1);
          expect(await h.dmiRead(0x04), 0);
          expect(await h.dmiRead(0x10), 1);
          expect(h.unstable, 0);
        });

        test('USER0 scans leave the tunnel alone', () async {
          final h = await _boot(half, atRise);
          await h.innerIr(0x11);
          await h.dmiWrite(0x10, 1);
          await h.user0Scan(40);
          await h.idle(5);
          expect(await h.dmiRead(0x10), 1);
          expect(await h.dmiRead(0x11), 0xCA3);
        });
      });
    }
}
