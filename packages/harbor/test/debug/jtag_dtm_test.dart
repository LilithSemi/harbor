import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

class _Bench {
  final Logic clk, tms, tdi, tckEn, rspOp;
  final JtagDtm dtm;
  int requests = 0;

  _Bench(this.clk, this.tms, this.tdi, this.tckEn, this.rspOp, this.dtm);

  int get _tdo => dtm.tdo.value.isValid ? dtm.tdo.value.toInt() : 0;

  Future<int> step(int tmsBit, int tdiBit) async {
    await clk.nextNegedge;
    final out = _tdo;
    tms.inject(tmsBit);
    tdi.inject(tdiBit);
    tckEn.inject(1);
    Simulator.registerAction(Simulator.time + 2, () {
      if (dtm.dmiReqValid.value.toBool()) {
        requests++;
      }
    });
    await clk.nextPosedge;
    tckEn.inject(0);
    return out;
  }

  Future<void> toIdle() async {
    for (var i = 0; i < 5; i++) {
      await step(1, 0);
    }
    await step(0, 0);
  }

  Future<int> scan(int n, int value, {required bool ir}) async {
    for (final t in [1, if (ir) 1, 0, 0]) {
      await step(t, 0);
    }
    var out = 0;
    for (var i = 0; i < n; i++) {
      out |= (await step(i == n - 1 ? 1 : 0, (value >> i) & 1)) << i;
    }
    await step(1, 0);
    await step(0, 0);
    return out;
  }

  Future<void> setIr(int v) => scan(5, v, ir: true);

  Future<int> dr(int n, int v) => scan(n, v, ir: false);
}

Future<_Bench> _boot() async {
  final clk = SimpleClockGenerator(10).clk;
  final reset = Logic(name: 'reset');
  final tms = Logic(name: 'tms');
  final tdi = Logic(name: 'tdi');
  final tckEn = Logic(name: 'tck_en');
  final rspOp = Logic(name: 'rsp_op', width: 2);
  final dtm = JtagDtm(idcode: 0x10e31913);
  dtm.input('clk').srcConnection! <= clk;
  dtm.input('reset').srcConnection! <= reset;
  dtm.input('tck_en').srcConnection! <= tckEn;
  dtm.input('tms').srcConnection! <= tms;
  dtm.input('tdi').srcConnection! <= tdi;
  dtm.input('trst_n').srcConnection! <= Const(1);
  dtm.input('dmi_rsp_data').srcConnection! <= Const(0x1234, width: 32);
  dtm.input('dmi_rsp_op').srcConnection! <= rspOp;
  await dtm.build();
  for (final l in [tms, tdi, tckEn]) {
    l.inject(0);
  }
  rspOp.inject(0);
  reset.inject(1);
  Simulator.setMaxSimTime(100000000);
  unawaited(Simulator.run());
  for (var i = 0; i < 4; i++) {
    await clk.nextPosedge;
  }
  reset.inject(0);
  final bench = _Bench(clk, tms, tdi, tckEn, rspOp, dtm);
  return bench;
}

int _dmi(int addr, int data, int op) => (addr << 34) | (data << 2) | op;

void main() {
  tearDown(() async {
    await Simulator.endSimulation();
    await Simulator.simulationEnded;
    await Simulator.reset();
  });

  test('Test-Logic-Reset loads IDCODE into the IR', () async {
    final b = await _boot();
    await b.setIr(0x10);
    await b.toIdle();
    expect(await b.dr(32, 0), 0x10e31913);
  });

  test('the op status is sticky until dmireset', () async {
    final b = await _boot();
    await b.setIr(0x11);
    b.rspOp.inject(2);
    await b.dr(41, _dmi(0x11, 0, 1));
    await b.clk.nextPosedge;
    await b.clk.nextPosedge;
    b.rspOp.inject(0);
    expect((await b.dr(41, 0)) & 3, 2);
    expect((await b.dr(41, 0)) & 3, 2);
    await b.setIr(0x10);
    expect((await b.dr(32, 0) >> 10) & 3, 2);
    await b.dr(32, 1 << 16);
    expect((await b.dr(32, 0) >> 10) & 3, 0);
    await b.setIr(0x11);
    await b.dr(41, _dmi(0x11, 0, 1));
    expect((await b.dr(41, 0)) & 3, 0);
  });

  test('a dmi scan with op 3 sends no request', () async {
    final b = await _boot();
    await b.setIr(0x11);
    await b.dr(41, _dmi(0x10, 5, 3));
    expect(b.requests, 0);
    await b.dr(41, _dmi(0x10, 5, 2));
    expect(b.requests, 1);
  });
}
