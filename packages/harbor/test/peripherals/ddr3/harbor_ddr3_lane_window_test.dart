import 'package:harbor/harbor.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_spd_info.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../../util/reg_bus.dart';
import 'ddr3_spd_images.dart';
import 'harbor_ddr3_bench.dart';
import 'i2c_spd_model.dart';

/// The register windows on a 64-bit bus, with the upper word of each pair in
/// the upper byte lanes.
void main() {
  tearDown(Simulator.reset);

  for (final kind in [HarborFabricKind.axi4, HarborFabricKind.wishbone]) {
    test('the spd info window on a 64-bit ${kind.name} bus', () async {
      final board = HarborDdr3Board.kc705();
      final ddr = HarborDdr3(
        board: board,
        baseAddress: 0x80000000,
        clockHz: 100000000,
        protocol: kind,
        busDataWidth: 64,
        fastSim: true,
      );
      final top = Ddr3MemtestTop(ddr, bursts: 1);
      final fabricClk = SimpleClockGenerator(10).clk;
      final ddrClk = SimpleClockGenerator(10).clk;
      final bus = RegBus.attach(top, fabricClk, name: 'spd_info');
      final spd = board.config.spd!;
      final scl = Logic(name: 'bus_scl');
      final sda = Logic(name: 'bus_sda');
      final model = I2cSpdModel(
        scl: scl,
        sda: sda,
        muxResetN: top.output('mux_reset_n'),
        image: mt8jtf12864hz,
        muxAddr: spd.muxAddr!,
        spdAddr: spd.i2cAddr,
        muxChannel: spd.muxChannel!,
        nsPerUnit: 500,
      );
      scl <= ~(top.output('i2c_scl_oe') | model.sclLow);
      sda <= ~(top.output('i2c_sda_oe') | model.sdaLow);
      top.input('i2c_scl_in').srcConnection! <= scl;
      top.input('i2c_sda_in').srcConnection! <= sda;
      final run = await Ddr3TopRun.start(
        top,
        fabricClock: fabricClk,
        ddrClock: ddrClk,
        drive: {'i2c_scl_in': 1, 'i2c_sda_in': 1},
      );
      bus.idle();
      final done = await run.waitDdr(() => run.high('spd_done'), limit: 400000);
      expect(done, isTrue);

      Future<int> word(Ddr3SpdInfoReg r) async {
        final a = 4 * r.index;
        final lane = a & 4;
        final v = await bus.read(a, sel: 0xF << lane);
        return v >> (8 * lane) & 0xFFFFFFFF;
      }

      // An AXI4-Lite read has no size, so it selects one word.
      final wide = kind != HarborFabricKind.axi4;
      if (wide) expect(await bus.read(0), 0x08310E0A00000038);
      if (wide) expect(await bus.read(8), 0x2C80 << 32 | 1024);
      expect(await word(Ddr3SpdInfoReg.status), 0x38);
      expect(await word(Ddr3SpdInfoReg.geometry), 0x08310E0A);
      expect(await word(Ddr3SpdInfoReg.sizeMb), 1024);
      expect(await word(Ddr3SpdInfoReg.mfgId), 0x2C80);
      expect(await word(Ddr3SpdInfoReg.serial), 0x78563412);
      final odd = await bus.read(4, sel: 0xF0);
      expect(odd, 0x08310E0A << 32, reason: 'the odd word sits in the top');
      final even = await bus.read(0, sel: 0x0F);
      expect(even, 0x38, reason: 'the even word has no upper half');

      final wr = await bus.access(4, write: true, data: 1 << 32, sel: 0xF0);
      expect(wr.err, isTrue, reason: 'the block is read only');
      final past = await bus.access(0x28, write: false);
      expect(past.err, isTrue, reason: 'past the last word');
      await run.stop();
      expect(model.violations, isEmpty);
    });
  }

  for (final kind in HarborFabricKind.values) {
    test('the train window on a 64-bit ${kind.name} bus', () async {
      final ddr = HarborDdr3(
        board: HarborDdr3Board.artyS7(runtimeTrain: true),
        baseAddress: 0,
        clockHz: 100000000,
        protocol: kind,
        busDataWidth: 64,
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
      await run.waitDdr(() => run.high('init_done'), limit: 4000);

      final pass1 = 4 * Ddr3TrainReg.pass1.index;
      final sel = 4 * Ddr3TrainReg.resultSel.index;
      expect(pass1 + 4, sel, reason: 'the two words share one bus word');
      final low = await bus.read(pass1, sel: 0x0F);
      expect(low >> 32, 0);
      expect(
        await bus.read(sel, sel: 0xF0),
        0,
        reason: 'the select resets to 0',
      );

      // A write in the upper lane reaches the odd word.
      await bus.write(sel, 3 << 32, sel: 0xF0);
      expect(await bus.read(sel, sel: 0xF0), 3 << 32);
      if (kind != HarborFabricKind.axi4) {
        expect(await bus.read(pass1), 3 << 32 | low);
      }

      // A full 64-bit write leaves the even word read only and sets the odd one.
      await bus.write(pass1, 5 << 32 | 1);
      expect(await bus.read(sel, sel: 0xF0), 5 << 32);

      final bad = await bus.access(0x28, write: false);
      expect(bad.err, isTrue);
      await run.stop();
    });
  }
  test('a bus wider than 64 bits is refused', () {
    expect(
      () => HarborDdr3(
        board: HarborDdr3Board.kc705(),
        baseAddress: 0x80000000,
        clockHz: 100000000,
        protocol: HarborFabricKind.axi4,
        busDataWidth: 128,
        fastSim: true,
      ),
      throwsArgumentError,
    );
  });
}
