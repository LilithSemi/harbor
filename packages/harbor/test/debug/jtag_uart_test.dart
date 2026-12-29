import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../util/jtag_tap_host.dart';
import '../util/reg_bus.dart';

const _innerIdcode = 0x10e31913;

/// The result of one host exchange.
typedef _Xfer = ({int? got, bool accepted});

extension on JtagTapHost {
  /// Offers [byte] and reports the byte that the device gave and whether
  /// the device took the offered byte.
  Future<_Xfer> exchange(int? byte) async {
    final w = await uartScan(byte);
    return (
      got: w & 1 == 1 ? (w >> 1) & 0xFF : null,
      accepted: byte != null && (w >> 9) & 1 == 1,
    );
  }
}

class _Rig {
  final JtagTapHost host;
  final RegBus bus;
  final HarborJtagUart uart;
  final Logic reset;
  final int shift;
  _Rig(this.host, this.bus, this.uart, this.reset, this.shift);

  Future<int> rd(int r) async => (await bus.read(r << shift)) & 0xFF;

  Future<void> wr(int r, int v) => bus.write(r << shift, v);

  Future<int> lsr() => rd(5);
}

bool _running = false;

Future<_Rig> _boot(
  int half,
  bool shiftAtRise, {
  bool wide = false,
  int timeout = 1000000,
  bool present = true,
}) async {
  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic(name: 'reset');
  final jtck = Logic(name: 'jtck');
  final jtms = Logic(name: 'jtms');
  final jtdi = Logic(name: 'jtdi');
  final jshift = Logic(name: 'jshift');
  final jupdate = Logic(name: 'jupdate');
  final usr1 = Logic(name: 'usr1');
  final jrstn = Logic(name: 'jrstn');
  final por = Logic(name: 'por');

  final fe = JtagCycloneFrontEnd();
  fe.input('clk').srcConnection! <= clk;
  fe.input('jtck').srcConnection! <= jtck;
  fe.input('jtms').srcConnection! <= jtms;
  fe.input('jtdi').srcConnection! <= jtdi;
  fe.input('jshift').srcConnection! <= jshift;
  fe.input('jce1').srcConnection! <= usr1;
  fe.input('jrstn').srcConnection! <= jrstn;
  fe.input('por').srcConnection! <= por;

  final tunnel = JtagBscanTunnel(sampledInner: true, sharedFrontEnd: true);
  tunnel.input('clk').srcConnection! <= clk;
  tunnel.input('reset').srcConnection! <= reset;

  final uart = HarborJtagUart(
    baseAddress: 0x10000000,
    hostTimeoutCycles: timeout,
    busDataWidth: wide ? 32 : null,
    regShift: wide ? 2 : 0,
  );
  uart.input('clk').srcConnection! <= clk;
  uart.input('reset').srcConnection! <= reset;
  final tdouser = connectCycloneFrontEnd(fe, tunnel: tunnel, uart: uart);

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
  final dmBus = RegBus.attach(dm, clk, name: 'bus');
  final bus = RegBus.attach(uart, clk);

  await fe.build();
  await tunnel.build();
  await uart.build();
  await dtm.build();
  await dm.build();

  for (final l in [jtck, jtms, jtdi, jshift, jupdate, usr1]) {
    l.inject(0);
  }
  reset.inject(1);
  jrstn.inject(1);
  por.inject(1);
  bus.idle();
  dmBus.idle();
  Simulator.setMaxSimTime(2000000000);
  _running = true;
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
    tdouser,
    half,
    shiftAtRise,
  );
  await host.pulse(tms: 0, tdi: 0);
  final rig = _Rig(host, bus, uart, reset, wide ? 2 : 0);
  if (present) await host.exchange(null);
  return rig;
}

void main() {
  tearDown(() async {
    if (_running) {
      await Simulator.endSimulation();
      await Simulator.simulationEnded;
    }
    _running = false;
    await Simulator.reset();
  });

  for (final half in [4, 5, 8])
    for (final atRise in [false, true]) {
      final when = atRise ? 'at the TCK rise' : 'while TCK is low';
      group('TCK level of $half cycles, shift changes $when', () {
        test(
          'moves hi and ok through USER0 with a tunnel read between',
          () async {
            final r = await _boot(half, atRise);
            final h = r.host;
            expect(await r.lsr(), 0x60);

            expect((await h.exchange(0x68)).accepted, isTrue);
            expect(await r.lsr(), 0x61);
            await h.innerIr(0x11);
            expect(await h.dmiRead(0x11), 0xCA3);
            expect((await h.exchange(0x69)).accepted, isTrue);
            expect((await h.exchange(0x0A)).accepted, isTrue);
            expect(
              [for (var i = 0; i < 3; i++) await r.rd(0)],
              [0x68, 0x69, 0x0A],
            );
            expect(await r.lsr(), 0x60);

            for (final c in 'ok\n'.codeUnits) {
              await r.wr(0, c);
            }
            expect(await r.lsr(), 0x00);
            expect(await h.dmiRead(0x11), 0xCA3);
            final got = <int>[];
            for (var i = 0; i < 4; i++) {
              final x = await h.exchange(null);
              if (x.got != null) got.add(x.got!);
            }
            expect(String.fromCharCodes(got), 'ok\n');
            expect(await r.lsr(), 0x60);
            expect(await h.dmiRead(0x11), 0xCA3);
            expect(h.unstable, 0);
          },
        );

        test('keeps every byte when the FIFOs are full', () async {
          final r = await _boot(half, atRise);
          final h = r.host;
          final sent = [for (var i = 0; i < 20; i++) 0x41 + i];
          var next = 0;
          var rejected = 0;
          while (next < sent.length) {
            final x = await h.exchange(sent[next]);
            if (x.accepted) {
              next++;
            } else {
              rejected++;
              if (rejected > 3) break;
            }
          }
          expect(next, 16);
          expect(rejected, greaterThan(0));
          final got = <int>[];
          for (var i = 0; i < 16; i++) {
            got.add(await r.rd(0));
          }
          expect(await r.lsr(), 0x60);
          while (next < sent.length) {
            expect((await h.exchange(sent[next])).accepted, isTrue);
            next++;
          }
          for (var i = 0; i < 4; i++) {
            got.add(await r.rd(0));
          }
          expect(got, sent);
          expect(await r.lsr(), 0x60);

          // A write to a full TX FIFO is dropped, so 16 bytes come out.
          for (var i = 0; i < 18; i++) {
            await r.wr(0, 0x61 + i);
          }
          final out = <int>[];
          for (var i = 0; i < 20; i++) {
            final x = await h.exchange(null);
            if (x.got != null) out.add(x.got!);
          }
          expect(out, [for (var i = 0; i < 16; i++) 0x61 + i]);
          expect(h.unstable, 0);
        });

        test('sends and takes a byte in one scan', () async {
          final r = await _boot(half, atRise);
          final h = r.host;
          await r.wr(0, 0x5A);
          final x = await h.exchange(0xA5);
          expect(x.got, 0x5A);
          expect(x.accepted, isTrue);
          expect(await r.rd(0), 0xA5);
          expect((await h.exchange(null)).got, isNull);
        });

        test('ignores a scan that is not 10 bits long', () async {
          final r = await _boot(half, atRise);
          final h = r.host;
          await r.wr(0, 0x33);
          await h.user0Scan(9);
          await h.user0Scan(11);
          expect(await r.lsr(), 0x00);
          final x = await h.exchange(null);
          expect(x.got, 0x33);
          expect(await r.lsr(), 0x60);
        });

        test(
          'raises the interrupt for data and for an empty TX FIFO',
          () async {
            final r = await _boot(half, atRise);
            final h = r.host;
            expect(r.uart.interrupt.value.toInt(), 0);
            await r.wr(1, 0x01);
            await h.exchange(0x42);
            await r.host.wait(4);
            expect(r.uart.interrupt.value.toInt(), 1);
            expect(await r.rd(2), 0x04);
            expect(await r.rd(0), 0x42);
            await r.host.wait(4);
            expect(r.uart.interrupt.value.toInt(), 0);
            await r.wr(1, 0x03);
            await r.host.wait(4);
            expect(await r.rd(2), 0x02);
            await r.host.wait(4);
            expect(r.uart.interrupt.value.toInt(), 0);
          },
        );
      });
    }

  test('the divisor latch and the scratch register read back', () async {
    final r = await _boot(5, false);
    await r.wr(3, 0x83);
    await r.wr(0, 0x34);
    await r.wr(1, 0x12);
    expect([await r.rd(0), await r.rd(1)], [0x34, 0x12]);
    await r.wr(3, 0x03);
    await r.wr(7, 0x77);
    expect(await r.rd(7), 0x77);
    expect(await r.rd(0), 0);
    expect(await r.lsr(), 0x60);
  });

  test('the device tree node is an ns16550a with a clock rate', () {
    final node = HarborJtagUart(
      baseAddress: 0x10000000,
      hostTimeoutCycles: 100,
    ).dtNode;
    expect(node.compatible, ['harbor,jtag-uart', 'ns16550a']);
    expect(node.properties['clock-frequency'], HarborJtagUart.nominalClockHz);
    final sized = HarborJtagUart(
      baseAddress: 0x10000000,
      clockFrequency: 64000000,
    );
    expect(sized.dtNode.properties['clock-frequency'], 64000000);
  });

  test('regShift 2 needs a bus of 32 bits or more', () {
    expect(
      () => HarborJtagUart(
        baseAddress: 0x10000000,
        hostTimeoutCycles: 100,
        busDataWidth: 16,
        regShift: 2,
      ),
      throwsArgumentError,
    );
  });

  test('regShift 2 above 64 bits needs AXI4', () {
    HarborJtagUart(
      baseAddress: 0x10000000,
      hostTimeoutCycles: 100,
      busDataWidth: 128,
      regShift: 2,
      fabricKind: HarborFabricKind.axi4,
    );
    expect(
      () => HarborJtagUart(
        baseAddress: 0x10000000,
        hostTimeoutCycles: 100,
        busDataWidth: 128,
        regShift: 2,
        fabricKind: HarborFabricKind.tilelink,
      ),
      throwsArgumentError,
    );
  });

  test('other vendors refuse the console', () {
    final uart = HarborJtagUart(
      baseAddress: 0x10000000,
      hostTimeoutCycles: 100,
    );
    expect(
      () => uart.pinConstraints(
        const HarborFpgaTarget.ice40(device: 'up5k', package: 'sg48'),
        (_) => null,
        'u',
      ),
      throwsA(
        isA<UnsupportedError>().having(
          (e) => e.message,
          'message',
          contains('Cyclone IV only for now'),
        ),
      ),
    );
    expect(
      () => uart.pinConstraints(
        const HarborFpgaTarget.cyclone4e(),
        (_) => null,
        'u',
      ),
      returnsNormally,
    );
  });

  test('a 32-bit bus with regShift 2 reaches every register', () async {
    final r = await _boot(5, false, wide: true);
    final h = r.host;
    expect(await r.lsr(), 0x60);
    expect(await r.rd(6), 0xB0);
    expect((await h.exchange(0x68)).accepted, isTrue);
    expect(await r.lsr(), 0x61);
    expect(await r.rd(0), 0x68);
    await r.wr(7, 0x5C);
    expect(await r.rd(7), 0x5C);
    await r.wr(0, 0x5A);
    expect(await r.lsr(), 0x00);
    final x = await h.exchange(0xA5);
    expect(x.got, 0x5A);
    expect(await r.rd(0), 0xA5);
    await r.wr(1, 0x03);
    expect(await r.rd(1), 0x03);
    expect(h.unstable, 0);
  });

  for (final half in [4, 5]) {
    test('a scan with no shift changes nothing at TCK level $half', () async {
      final r = await _boot(half, false);
      final h = r.host;
      await r.wr(0, 0x33);
      await h.emptyScan();
      await h.emptyScan();
      expect(await r.lsr(), 0x00);
      final x = await h.exchange(0x44);
      expect(x.got, 0x33);
      expect(x.accepted, isTrue);
      expect(await r.rd(0), 0x44);
      expect(await r.lsr(), 0x60);
    });

    test(
      'a scan that leaves through TLR changes nothing at TCK level $half',
      () async {
        final r = await _boot(half, false);
        final h = r.host;
        await r.wr(0, 0x33);
        await h.abortScan(4);
        await h.abortScan(10);
        await h.abortScan(12);
        expect(await r.lsr(), 0x00);
        expect(await r.lsr() & 1, 0);
        final x = await h.exchange(null);
        expect(x.got, 0x33);
        expect(await r.lsr(), 0x60);
      },
    );
  }

  test(
    'a system reset at run time keeps USER0 and USER1 scans working',
    () async {
      final r = await _boot(5, false);
      final h = r.host;
      await h.innerIr(0x11);
      expect(await h.dmiRead(0x11), 0xCA3);
      r.reset.inject(1);
      await h.wait(4);
      r.reset.inject(0);
      await h.wait(2);
      expect((await h.exchange(0x62)).accepted, isTrue);
      expect(await r.rd(0), 0x62);
      await h.innerIr(0x11);
      expect(await h.dmiRead(0x11), 0xCA3);
      expect((await h.exchange(0x63)).accepted, isTrue);
      expect(await r.rd(0), 0x63);
    },
  );

  test('with no host a long burst of TX bytes finishes at once', () async {
    final r = await _boot(5, false, timeout: 3000, present: false);
    final h = r.host;
    expect(await r.rd(6), 0x90);
    for (var i = 0; i < 40; i++) {
      await r.wr(0, 0x30 + i);
      expect(await r.lsr(), 0x60);
    }
    expect((await h.exchange(null)).got, isNull);
    expect(await r.rd(6), 0xB0);
  });

  test(
    'the host timeout drops queued bytes and a scan brings the host back',
    () async {
      final r = await _boot(5, false, timeout: 3000, present: false);
      final h = r.host;
      expect((await h.exchange(0x41)).accepted, isTrue);
      expect(await r.rd(6), 0xB0);
      expect(await r.rd(0), 0x41);
      await r.wr(0, 0x31);
      await r.wr(0, 0x32);
      expect(await r.lsr(), 0x00);
      await h.wait(3500);
      expect(await r.rd(6), 0x90);
      expect(await r.lsr(), 0x60);
      await r.wr(0, 0x33);
      expect(await r.lsr(), 0x60);
      expect((await h.exchange(null)).got, isNull);
      expect(await r.rd(6), 0xB0);
      await r.wr(0, 0x34);
      expect(await r.lsr(), 0x00);
      expect((await h.exchange(null)).got, 0x34);
    },
  );

  test('a SoC build refuses a console with no front end', () async {
    final soc = HarborSoC(name: 'NoFe', compatible: 'test,nofe');
    soc.addPeripheral(
      HarborJtagUart(baseAddress: 0x10000000, hostTimeoutCycles: 100),
    );
    await expectLater(soc.build(), throwsA(isA<StateError>()));
  });
}
