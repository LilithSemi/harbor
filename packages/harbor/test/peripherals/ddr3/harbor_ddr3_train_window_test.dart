import 'package:harbor/harbor.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../../util/reg_bus.dart';
import 'ddr3_train_window_driver.dart' show cmdWord;
import 'harbor_ddr3_bench.dart';

/// The training register window of a runtime board, reached through the
/// `train` bus slave port and its clock crossing.
Future<void> check(HarborFabricKind kind) async {
  final ddr = HarborDdr3(
    board: HarborDdr3Board.artyS7(runtimeTrain: true),
    baseAddress: 0,
    clockHz: 100000000,
    protocol: kind,
    phyStandIn: true,
    fastInit: true,
    useSpd: false,
  );
  final top = Ddr3MemtestTop(ddr, bursts: 1);
  final fabricClk = SimpleClockGenerator(20).clk;
  final bus = RegBus.attach(top, fabricClk, name: 'train');
  final run = await Ddr3TopRun.start(
    top,
    fabricClock: fabricClk,
    drive: {'sim_idelay_rdy': 1},
  );
  bus.idle();
  // The hardware sequence waits for firmware.
  await run.waitDdr(() => run.high('init_done'), limit: 4000);
  Future<int> status() => bus.read(4 * Ddr3TrainReg.status.index);
  int bit(int v, int b) => v >> b & 1;
  final st0 = await status();
  expect(st0 >> 12 & 0xF, Ddr3CalState.firmware.index);
  expect(bit(st0, 4), 0, reason: 'no reject yet');

  // A full word write starts a delay load that the stand-in PHY acks.
  await bus.write(
    4 * Ddr3TrainReg.cmd.index,
    cmdWord(Ddr3TrainCmd.dly, sel: Ddr3DlySel.readDqs, bit: 9, value: 3),
  );
  final want = cmdWord(
    Ddr3TrainCmd.dly,
    sel: Ddr3DlySel.readDqs,
    bit: 9,
    value: 3,
  );
  // The window shows the last command once the engine has taken it.
  var last = await bus.read(4 * Ddr3TrainReg.cmd.index);
  for (var i = 0; i < 400 && last != want; i++) {
    last = await bus.read(4 * Ddr3TrainReg.cmd.index);
  }
  expect(last, want);
  var st = await status();
  for (var i = 0; i < 400 && bit(st, 0) == 1; i++) {
    st = await status();
  }
  expect(bit(st, 0), 0, reason: 'busy ends');
  expect(bit(st, 4), 0, reason: 'a full word write is not rejected');

  // A part word write is rejected.
  await bus.write(
    4 * Ddr3TrainReg.cmd.index,
    cmdWord(Ddr3TrainCmd.dly, sel: Ddr3DlySel.readDqs, bit: 9, value: 4),
    sel: 0x3,
  );
  expect(bit(await status(), 4), 1, reason: 'reject sets');

  // An address past the window answers with ERR, and bus_error follows. An
  // AXI4-Lite read answers one access late through this crossing, so AXI4
  // checks a write there.
  final bad = await bus.access(
    0x24,
    write: kind == HarborFabricKind.axi4,
    data: 0,
  );
  expect(bad.err, isTrue);
  await run.waitFabric(() => run.high('bus_error'), limit: 20);
  final busErr = run.high('bus_error');
  await run.stop();
  expect(busErr, isTrue, reason: 'bus_error includes the train port');
}

void main() {
  tearDown(Simulator.reset);

  for (final kind in [HarborFabricKind.axi4, HarborFabricKind.wishbone]) {
    test('the train window through the ${kind.name} port', () => check(kind));
  }
}
