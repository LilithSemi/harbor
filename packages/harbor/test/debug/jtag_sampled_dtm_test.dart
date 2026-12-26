import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../util/jtag_tap_host.dart';
import '../util/reg_bus.dart';

const _innerIdcode = 0x10e31913;

Future<JtagTapHost> _boot(int half, bool shiftAtRise) async {
  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic(name: 'reset');
  final jrstn = Logic(name: 'jrstn');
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
  tunnel.input('jrstn').srcConnection! <= jrstn;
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
  jrstn.inject(1);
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
  final host = JtagTapHost(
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

/// A host on the user register that behaves like the one on the board.
Future<JtagTapHost> _bootRegister(bool shiftAtRise) async {
  final clk = SimpleClockGenerator(10).clk;
  final jtck = Logic(name: 'jtck');
  final jtms = Logic(name: 'jtms');
  final jtdi = Logic(name: 'jtdi');
  final jshift = Logic(name: 'jshift');
  final jupdate = Logic(name: 'jupdate');
  final usr1 = Logic(name: 'usr1');
  final reg = JtagBoardRegister(clk, jtck, jshift, jtdi);
  await reg.build();
  for (final l in [jtck, jtms, jtdi, jshift, jupdate, usr1]) {
    l.inject(0);
  }
  Simulator.setMaxSimTime(2000000000);
  unawaited(Simulator.run());
  final host = JtagTapHost(
    clk,
    jtck,
    jtms,
    jtdi,
    jshift,
    jupdate,
    usr1,
    reg.output('tdo'),
    4,
    shiftAtRise,
  );
  await host.wait(4);
  await host.pulse(tms: 0, tdi: 0);
  return host;
}

int _value(List<int> bits) {
  var v = 0;
  for (var i = 0; i < bits.length; i++) {
    v |= bits[i] << i;
  }
  return v;
}

void main() {
  tearDown(() async {
    await Simulator.endSimulation();
    await Simulator.simulationEnded;
    await Simulator.reset();
  });

  for (final atRise in [false, true]) {
    final when = atRise ? 'at the TCK rise' : 'while TCK is low';
    group('board register, shift changes $when', () {
      test('three 8-bit scans read 80, 52 and 9E', () async {
        final h = await _bootRegister(atRise);
        final got = <int>[];
        for (final v in [0xA5, 0x3C, 0x01]) {
          got.add(
            _value(await h.scan([for (var i = 0; i < 8; i++) (v >> i) & 1])),
          );
        }
        expect(got, [0x80, 0x52, 0x9E]);
      });

      test('16-bit scans of 0x0001 each read 0x0080', () async {
        final h = await _bootRegister(atRise);
        for (var n = 0; n < 3; n++) {
          final bits = [for (var i = 0; i < 16; i++) i == 0 ? 1 : 0];
          expect(_value(await h.scan(bits)), 0x0080);
        }
      });
    });
  }

  // The safe limit is TCK at f_sys / 8, which is a level of 4 system clock
  // cycles. 8 is half of that speed. The hard TAP can change shiftuser at the
  // rising TCK edge or while TCK is low.
  for (final half in [4, 8])
    for (final atRise in [false, true]) {
      final when = atRise ? 'at the TCK rise' : 'while TCK is low';
      group('TCK level of $half cycles, shift changes $when', () {
        test('answers the nested-tap frames of OpenOCD bit for bit', () async {
          final h = await _boot(half, atRise);
          Future<List<int>> dr(int n, int out) async {
            final (_, tdo) = await h.tunnelFrame(1, n, out);
            return tdo;
          }

          await h.innerIr(0x10);
          final dtmcs = await dr(32, 0);
          expect(dtmcs.sublist(0, 9), List.filled(9, 0));
          expect(dtmcs.sublist(9, 16), [1, 0, 0, 0, 1, 1, 1]);
          expect(dtmcs.sublist(16), List.filled(dtmcs.length - 16, 0));
          await h.innerIr(0x11);
          await dr(41, (0x11 << 34) | 1);
          final rsp = _value((await dr(41, 0)).sublist(9, 9 + 41));
          expect(rsp >> 34, 0x11);
          expect((rsp >> 2) & 0xFFFFFFFF, 0xCA3);
          expect(rsp & 3, 0);
          await dr(41, (0x10 << 34) | (1 << 2) | 2);
          await dr(41, (0x10 << 34) | 1);
          final back = _value((await dr(41, 0)).sublist(9, 9 + 41));
          expect((back >> 2) & 0xFFFFFFFF, 1);
          expect(h.unstable, 0);
        });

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
