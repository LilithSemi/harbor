import 'package:harbor/harbor.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_phy_xilinx.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

import '../../bus/port/port_harness.dart';

const _phy = Ddr3PhyXilinxConfig(bank: Ddr3XilinxBank.hr, tCkPs: 2500);

/// A stand-in PHY with the DFI on ports.
class _Top extends BridgeModule {
  _Top(Ddr3PhyXilinxFault fault) : super('PhyHoldTop_${fault.name}') {
    final c = Ddr3PhyXilinx.dfiFor(const HarborDdrConfig.ax7203(), _phy);
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final dfi = Ddr3Dfi(c);
    final inner = dfi.clone()
      ..connectIO(
        this,
        dfi,
        inputTags: {PairDirection.fromConsumer},
        outputTags: {PairDirection.fromProvider},
      );
    final phy = Ddr3PhyXilinx(
      input('clk'),
      input('reset'),
      dfi: inner,
      config: _phy,
      standIn: true,
      fault: fault,
    );
    for (final i in phy.inputs.values) {
      if (!i.name.startsWith('sim_')) continue;
      createPort(i.name, PortDirection.input, width: i.width);
      i.srcConnection! <= input(i.name);
    }
    for (final o in phy.outputs.values) {
      if (!o.name.startsWith('sim_') && !o.name.startsWith('phy_')) continue;
      addOutput(o.name, width: o.width) <= o;
    }
  }
}

/// Cycles of the last read data, the ack of a read delay request made while
/// the read is in flight, and the IDELAYE2 loads after the request.
Future<({int lastValid, int ack, List<int> loads, int overlap})> _run(
  Ddr3PhyXilinxFault fault, {
  bool together = false,
}) async {
  final top = _Top(fault);
  final s = Sim(top);
  await s.start();
  var cycle = 0;
  var lastValid = -1;
  var ack = -1;
  var reqAt = -1;
  final loads = <int>[];
  s.onRise(() {
    cycle++;
    final v = top.output('dfi_rddata_valid').previousValue;
    if (v != null && v.isValid && v.toInt() != 0) lastValid = cycle;
    if (reqAt < 0) return;
    if (top.output('dfi_dly_ack').previousValue == LogicValue.one && ack < 0) {
      ack = cycle;
    }
    if (top.output('sim_idelay_ld').previousValue == LogicValue.one) {
      loads.add(cycle);
    }
  });
  s.set('dfi_init_start', 1);
  s.set('sim_idelay_rdy', 1);
  s.set('reset', 1);
  await s.cycles(4);
  s.set('reset', 0);
  await s.cycles(80);
  expect(top.output('dfi_init_complete').value.toInt(), 1);
  s.set('dfi_rddata_en', 0xF);
  if (together) {
    // The read starts in the cycle of the request.
    s.set('dfi_dly_req', 1);
    s.set('dfi_dly_sel', Ddr3DlySel.readDq.index);
  }
  await s.cycles(1);
  s.set('dfi_rddata_en', 0);
  s.set('dfi_dly_req', 1);
  s.set('dfi_dly_sel', Ddr3DlySel.readDq.index);
  s.set('dfi_dly_op', Ddr3DlyOp.load.index);
  s.set('dfi_dly_value', 9);
  reqAt = cycle;
  await s.cycles(60);
  await s.stop();
  final overlap = top.output('phy_dly_overlap').value.toInt();
  return (lastValid: lastValid, ack: ack, loads: loads, overlap: overlap);
}

void main() {
  tearDown(Simulator.reset);

  test('a read delay request waits for the reads in flight', () async {
    final r = await _run(Ddr3PhyXilinxFault.none);
    expect(r.lastValid, greaterThan(0));
    expect(r.ack, greaterThan(r.lastValid));
    expect(r.loads, isNotEmpty);
    // The IDELAYE2 load is one pulse, after the pipeline holds no read and
    // before the ack.
    expect(r.loads, hasLength(1));
    expect(r.loads.first, greaterThanOrEqualTo(r.lastValid - 1));
    expect(r.ack - r.loads.first, inInclusiveRange(1, 5));
    expect(r.overlap, 0, reason: 'the request came after the read started');
  });

  test('without the hold the request is answered while the read is in '
      'flight', () async {
    final r = await _run(Ddr3PhyXilinxFault.noReadHold);
    expect(r.ack, greaterThan(0));
    expect(r.ack, lessThan(r.lastValid));
  });

  test(
    'a read that starts with a read delay request sets phy_dly_overlap',
    () async {
      final r = await _run(Ddr3PhyXilinxFault.none, together: true);
      expect(r.overlap, 1);
    },
  );
}
