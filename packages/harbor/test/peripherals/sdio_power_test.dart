import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

const _ctrl = 0x00;
const _powerOff = 1 << 10;
const _powerPresent = 1 << 11;

class _Rig {
  final HarborSdioController sdio;
  final Logic clk = SimpleClockGenerator(10).clk;
  final Logic reset = Logic(name: 'reset');
  final Logic stb = Logic(name: 'stb');
  final Logic we = Logic(name: 'we');
  final Logic adr = Logic(name: 'adr', width: 12);
  final Logic mosi = Logic(name: 'mosi', width: 32);

  _Rig(HarborSdioConfig config)
    : sdio = HarborSdioController(baseAddress: 0x60000000, config: config);

  Future<void> start() async {
    sdio.input('clk').srcConnection! <= clk;
    sdio.input('reset').srcConnection! <= reset;
    sdio.input('bus_CYC').srcConnection! <= stb;
    sdio.input('bus_STB').srcConnection! <= stb;
    sdio.input('bus_WE').srcConnection! <= we;
    sdio.input('bus_ADR').srcConnection! <= adr;
    sdio.input('bus_DAT_MOSI').srcConnection! <= mosi;
    sdio.input('bus_SEL').srcConnection! <= Const(0xF, width: 4);
    sdio.input('sd_cmd_in').srcConnection! <= Const(1);
    sdio.input('sd_cd').srcConnection! <= Const(0);
    sdio.input('sd_dat_in').srcConnection! <= Const(0, width: 4);
    for (final e in sdio.inputs.entries) {
      if (e.key.startsWith('dma_')) {
        e.value.srcConnection! <= Const(0, width: e.value.width);
      }
    }
    await sdio.build();
    reset.inject(1);
    stb.inject(0);
    we.inject(0);
    adr.inject(0);
    mosi.inject(0);
    Simulator.setMaxSimTime(200000);
    unawaited(Simulator.run());
    await clk.nextPosedge;
    await clk.nextPosedge;
  }

  Future<void> write(int addr, int data) async {
    adr.inject(addr);
    mosi.inject(data);
    we.inject(1);
    stb.inject(1);
    await clk.nextPosedge;
    while (sdio.output('bus_ACK').value.toInt() != 1) {
      await clk.nextPosedge;
    }
    stb.inject(0);
    we.inject(0);
    await clk.nextPosedge;
  }

  Future<int> read(int addr) async {
    adr.inject(addr);
    we.inject(0);
    stb.inject(1);
    await clk.nextPosedge;
    while (sdio.output('bus_ACK').value.toInt() != 1) {
      await clk.nextPosedge;
    }
    final v = sdio.output('bus_DAT_MISO').value.toInt();
    stb.inject(0);
    await clk.nextPosedge;
    return v;
  }

  int get pin => sdio.output('sd_power').value.toInt();
}

void main() {
  tearDown(Simulator.reset);

  for (final activeLow in [true, false]) {
    final on = activeLow ? 0 : 1;
    final name = activeLow ? 'active low' : 'active high';

    test('$name: the card is powered after reset', () async {
      final rig = _Rig(
        HarborSdioConfig(cardPowerSwitch: true, cardPowerActiveLow: activeLow),
      );
      await rig.start();
      expect(rig.pin, on, reason: 'powered in reset');
      rig.reset.inject(0);
      await rig.clk.nextPosedge;
      expect(rig.pin, on);
      final ctrl = await rig.read(_ctrl);
      expect(ctrl & _powerOff, 0);
      expect(ctrl & _powerPresent, _powerPresent);
      await Simulator.endSimulation();
    });

    test('$name: a write turns the power off and on', () async {
      final rig = _Rig(
        HarborSdioConfig(cardPowerSwitch: true, cardPowerActiveLow: activeLow),
      );
      await rig.start();
      rig.reset.inject(0);
      await rig.clk.nextPosedge;
      await rig.write(_ctrl, _powerOff);
      expect(rig.pin, 1 - on);
      expect((await rig.read(_ctrl)) & _powerOff, _powerOff);
      await rig.write(_ctrl, _powerOff | 0x1);
      expect(rig.pin, 1 - on);
      await rig.write(_ctrl, 0x1);
      expect(rig.pin, on);
      expect((await rig.read(_ctrl)) & _powerOff, 0);
      await Simulator.endSimulation();
    });
  }

  test('a write that leaves bit 10 clear keeps the power on', () async {
    final rig = _Rig(
      const HarborSdioConfig(cardPowerSwitch: true, cardPowerActiveLow: true),
    );
    await rig.start();
    rig.reset.inject(0);
    await rig.clk.nextPosedge;
    await rig.write(_ctrl, 0x1 | (1 << 4));
    expect(rig.pin, 0);
    await Simulator.endSimulation();
  });

  test('a reset powers a cut card again', () async {
    final rig = _Rig(
      const HarborSdioConfig(cardPowerSwitch: true, cardPowerActiveLow: true),
    );
    await rig.start();
    rig.reset.inject(0);
    await rig.clk.nextPosedge;
    await rig.write(_ctrl, _powerOff);
    expect(rig.pin, 1);
    rig.reset.inject(1);
    await rig.clk.nextPosedge;
    await rig.clk.nextPosedge;
    expect(rig.pin, 0);
    await Simulator.endSimulation();
  });

  test('a build with no switch has no output and no bits', () async {
    final rig = _Rig(const HarborSdioConfig.sd());
    await rig.start();
    expect(rig.sdio.outputs.containsKey('sd_power'), isFalse);
    rig.reset.inject(0);
    await rig.clk.nextPosedge;
    await rig.write(_ctrl, _powerOff | 0x1);
    expect((await rig.read(_ctrl)) & (_powerOff | _powerPresent), 0);
    await Simulator.endSimulation();
  });

  test('a build with no switch keeps its definition name', () {
    expect(
      HarborSdioController(baseAddress: 0).definitionName,
      isNot(contains('pw')),
    );
    expect(
      HarborSdioController(
        baseAddress: 0,
        config: const HarborSdioConfig(cardPowerSwitch: true),
      ).definitionName,
      isNot(
        HarborSdioController(
          baseAddress: 0,
          config: const HarborSdioConfig(
            cardPowerSwitch: true,
            cardPowerActiveLow: true,
          ),
        ).definitionName,
      ),
    );
  });
}
