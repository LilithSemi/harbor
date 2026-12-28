import 'package:harbor/harbor.dart';
import 'package:harbor/src/peripherals/ddr3/ddr3_spd_info.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../../util/reg_bus.dart';
import 'ddr3_spd_images.dart';
import 'harbor_ddr3_bench.dart';
import 'i2c_spd_model.dart';

/// The SPD results of a KC705 build, read through the `spd_info` port after
/// an SPD read from the EEPROM model.
/// Runs a KC705 build against an EEPROM model with [image] and [mode], waits
/// for `spd_done`, and returns the `status` word read through the bus.
Future<int> _statusWord(List<int> image, I2cSpdMode mode) async {
  final board = HarborDdr3Board.kc705();
  final ddr = HarborDdr3(
    board: board,
    baseAddress: 0x80000000,
    clockHz: 100000000,
    protocol: HarborFabricKind.axi4,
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
    image: image,
    mode: mode,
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
  final word = await bus.read(4 * Ddr3SpdInfoReg.status.index);
  await run.stop();
  return word;
}

void main() {
  tearDown(Simulator.reset);

  test('firmware reads the fitted geometry and the module identity', () async {
    final board = HarborDdr3Board.kc705();
    final ddr = HarborDdr3(
      board: board,
      baseAddress: 0x80000000,
      clockHz: 100000000,
      protocol: HarborFabricKind.axi4,
      fastSim: true,
    );
    final top = Ddr3MemtestTop(ddr, bursts: 1);
    expect(ddr.spdInfoBase, ddr.trainBase + HarborDdr3.trainWindowSize);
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
      // One controller clock is 10 units at the 200 kHz SPD sim clock.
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
    expect(run.out('spd_status'), 0);

    Future<int> reg(Ddr3SpdInfoReg r) => bus.read(4 * r.index);
    // Module type 0x3 (SO-DIMM) in [7:4], done in [3], status ok.
    expect(await reg(Ddr3SpdInfoReg.status), 0x38);
    // 10 column bits, 14 row bits, 1 rank, 3 bank bits, x8 devices.
    expect(await reg(Ddr3SpdInfoReg.geometry), 0x08310E0A);
    expect(await reg(Ddr3SpdInfoReg.sizeMb), 1024);
    expect(await reg(Ddr3SpdInfoReg.mfgId), 0x2C80);
    expect(await reg(Ddr3SpdInfoReg.serial), 0x78563412);
    final part = <int>[];
    for (final r in [
      Ddr3SpdInfoReg.part0,
      Ddr3SpdInfoReg.part1,
      Ddr3SpdInfoReg.part2,
      Ddr3SpdInfoReg.part3,
      Ddr3SpdInfoReg.part4,
    ]) {
      final v = await reg(r);
      for (var b = 0; b < 4; b++) {
        part.add(v >> (8 * b) & 0xFF);
      }
    }
    expect(String.fromCharCodes(part.sublist(0, 18)), 'MT8JTF12864HZ-1G6 ');
    expect(part.sublist(18), [0, 0]);

    final write = await bus.access(0, write: true, data: 1);
    expect(write.err, isTrue, reason: 'the block is read only');
    final past = await bus.access(0x28, write: false);
    expect(past.err, isTrue, reason: 'past the last word');
    await run.stop();
    expect(model.violations, isEmpty);
  });

  test('the module type reads back for a UDIMM image', () async {
    final word = await _statusWord(spdImage({3: 0x02}), I2cSpdMode.good);
    expect(word, 0x28);
  });

  test('the module type reads back for a SO-DIMM image', () async {
    final word = await _statusWord(spdImage({3: 0x03}), I2cSpdMode.good);
    expect(word, 0x38);
  });

  test('the module type reads 0 when no module answers', () async {
    final word = await _statusWord(mt8jtf12864hz, I2cSpdMode.absent);
    expect(word >> 4 & 0xF, 0);
    expect(word & 0x8, 0x8, reason: 'done is high');
    expect(word & 0x7, isNot(0), reason: 'the status shows the failure');
  });
}
