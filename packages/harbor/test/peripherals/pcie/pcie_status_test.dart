import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../../util/reg_bus.dart';

class _Dut {
  final HarborPcieStatus status;
  final Logic clk;
  final RegBus bus;
  final List<Logic> words;
  final Logic? userClk;
  final List<Logic> fabricWords;
  _Dut(
    this.status,
    this.clk,
    this.bus,
    this.words,
    this.userClk,
    this.fabricWords,
  );

  static Future<_Dut> start({
    HarborFabricKind kind = HarborFabricKind.wishbone,
    bool userClockRuns = true,
    int? wideWord,
    int fabricCount = 0,
  }) async {
    final clk = SimpleClockGenerator(10).clk;
    final Logic userClk = userClockRuns
        ? SimpleClockGenerator(16).clk
        : (Logic()..inject(0));
    final words = [for (var i = 0; i < 3; i++) Logic(width: 32)];
    final fabricWords = [
      for (var i = 0; i < fabricCount; i++) Logic(width: 32),
    ];
    final status = HarborPcieStatus(
      baseAddress: 0x1000,
      userClk: userClk,
      words: words,
      fabricWords: fabricWords,
      caps: 0x1234,
      wideWord: wideWord,
      fabricKind: kind,
    );
    final reset = Logic(name: 'reset')..inject(1);
    status.input('clk').srcConnection! <= clk;
    status.input('reset').srcConnection! <= reset;
    final bus = RegBus.attach(status, clk, kind: kind);
    await status.build();
    bus.idle();
    for (final (i, w) in words.indexed) {
      w.inject(0x100 + i);
    }
    for (final (i, w) in fabricWords.indexed) {
      w.inject(0x200 + i);
    }
    Simulator.setMaxSimTime(20000000);
    unawaited(Simulator.run());
    for (var i = 0; i < 4; i++) {
      await clk.nextPosedge;
    }
    reset.inject(0);
    await clk.nextPosedge;
    return _Dut(
      status,
      clk,
      bus,
      words,
      userClockRuns ? userClk : null,
      fabricWords,
    );
  }

  Future<int> read(int offset) async =>
      (await bus.read(0x1000 + offset, sel: 0x0f)) & 0xffffffff;
}

void main() {
  tearDown(Simulator.reset);

  for (final kind in HarborFabricKind.values) {
    test('the registers read on ${kind.name}', () async {
      final d = await _Dut.start(kind: kind);
      expect(await d.read(0x00), HarborPcieStatus.identifier);
      expect(await d.read(0x08), 0x1234);
      for (var i = 0; i < 3; i++) {
        expect(await d.read(0x10 + 8 * i), 0x100 + i, reason: 'word $i');
      }
      expect(await d.read(0x10 + 8 * 3), 0, reason: 'past the words');
      expect(await d.read(0x800), 0, reason: 'past the registers');
      await d.bus.write(0x1000 + 0x10, 0xffff);
      expect(await d.read(0x10), 0x100, reason: 'writes are ignored');
      await Simulator.endSimulation();
    });
  }

  test('a word that changes on every user clock never reads torn', () async {
    final d = await _Dut.start();
    var count = 0;
    final sub = d.userClk!.negedge.listen((_) {
      count++;
      final v = count & 0xffff;
      d.words[0].inject(v | v << 16);
      d.words[1].inject(~(v | v << 16) & 0xffffffff);
    });
    final seen = <int>{};
    for (var i = 0; i < 40; i++) {
      final w = await d.read(0x10);
      expect(w & 0xffff, w >> 16, reason: 'read $i is $w');
      seen.add(w);
    }
    await sub.cancel();
    expect(seen.length, greaterThan(10), reason: 'the value was moving');
    await Simulator.endSimulation();
  });

  test('both halves of a wide word come from one capture', () async {
    final d = await _Dut.start(wideWord: 0);
    var count = 0;
    final sub = d.userClk!.negedge.listen((_) {
      count++;
      d.words[0].inject(count);
      d.words[1].inject(~count & 0xffffffff);
    });
    for (var i = 0; i < 40; i++) {
      final low = await d.read(0x10);
      final high = await d.read(0x18);
      expect(high, ~low & 0xffffffff, reason: 'pair $i');
    }
    await sub.cancel();
    await Simulator.endSimulation();
  });

  test('a read ends when the user clock does not run', () async {
    final d = await _Dut.start(userClockRuns: false);
    expect(await d.read(0x00), HarborPcieStatus.identifier);
    expect(await d.read(0x10), 0xffffffff);
    expect(await d.read(0x18), 0xffffffff);
    await Simulator.endSimulation();
  });

  test('the SoC clock words read after the user clock words', () async {
    final d = await _Dut.start(fabricCount: 2);
    expect(await d.read(0x10 + 8 * 2), 0x102);
    expect(await d.read(0x10 + 8 * 3), 0x200, reason: 'first debug word');
    expect(await d.read(0x10 + 8 * 4), 0x201, reason: 'second debug word');
    expect(await d.read(0x10 + 8 * 5), 0, reason: 'past the words');
    d.fabricWords[0].inject(0x03ffffff);
    expect(await d.read(0x10 + 8 * 3), 0x03ffffff);
    await d.bus.write(0x1000 + 0x10 + 8 * 3, 0xffff);
    expect(await d.read(0x10 + 8 * 3), 0x03ffffff, reason: 'read only');
    await Simulator.endSimulation();
  });

  test('the SoC clock words read with the user clock stopped', () async {
    final d = await _Dut.start(userClockRuns: false, fabricCount: 1);
    expect(await d.read(0x10 + 8 * 3), 0x200);
    expect(await d.read(0x10), 0xffffffff);
    await Simulator.endSimulation();
  });

  test('a wide word needs a word after it', () {
    expect(
      () => HarborPcieStatus(
        baseAddress: 0,
        userClk: Logic(),
        words: [Logic(width: 32)],
        caps: 0,
        wideWord: 0,
      ),
      throwsArgumentError,
    );
  });
}
