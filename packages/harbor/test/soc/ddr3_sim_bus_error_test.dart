import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

class _Probe extends BridgeModule {
  _Probe(WishboneConfig cfg) : super('Probe', name: 'probe') {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    final bus =
        addInterface(
              WishboneInterface(cfg),
              name: 'bus',
              role: PairRole.provider,
            ).internalInterface
            as WishboneInterface;
    bus.cyc <= Const(0);
    bus.stb <= Const(0);
    bus.we <= Const(0);
    bus.adr <= Const(0, width: 32);
    bus.datMosi <= Const(0, width: 32);
    bus.sel <= Const(0xF, width: 4);
  }
}

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  test('a sim target HarborDdr3 gives bus_error', () async {
    const target = HarborSimTarget(topCell: 'soc');
    final soc = HarborSoC(
      name: 'DdrSimSoc',
      compatible: 'test,ddr-sim',
      target: target,
    );
    soc.addMaster(
      _Probe(const WishboneConfig(addressWidth: 32, dataWidth: 32)),
      busInterfaceName: 'bus',
    );
    final ddr = HarborDdr3(
      config: const HarborDdrConfig.orangeCrab(),
      baseAddress: 0x40000000,
      clockHz: 100000000,
      target: target,
      busAddressWidth: 32,
    );
    soc.addPeripheral(ddr);
    soc.buildFabric();
    expect(soc.exposeBusError, returnsNormally);
    expect(ddr.busError.width, 1);
    // The Wishbone port flag for a write error no beat carried.
    expect(ddr.busWriteError, isNotNull);
    expect(soc.output('bus_write_error').width, 1);
    expect(ddr.fastSim, isFalse);
  });

  for (final external in [false, true]) {
    test('a sim target build has no \$fatal and its memory ports '
        '(external memory $external)', () async {
      const target = HarborSimTarget(topCell: 'soc');
      final ddr = HarborDdr3(
        config: const HarborDdrConfig.artyS7(),
        baseAddress: 0x40000000,
        clockHz: 100000000,
        ckPeriodPs: 2500,
        protocol: HarborFabricKind.axi4,
        readChannels: 2,
        idWidth: 2,
        target: target,
        simExternalMem: external,
      );
      expect(ddr.output('cal_done').width, 1);
      expect(
        ddr.outputs.keys.contains('mem_stb'),
        external,
        reason: 'mem_* ports only with simExternalMem',
      );
      if (external) {
        for (final p in ['mem_we', 'mem_adr', 'mem_dat_w', 'mem_sel']) {
          expect(ddr.output(p).width, greaterThan(0));
        }
        expect(ddr.input('mem_ack').width, 1);
        expect(ddr.input('mem_dat_r').width, 32);
      }
      await ddr.build();
      final sv = SynthBuilder(
        ddr,
        SystemVerilogSynthesizer(),
      ).getSynthFileContents().map((f) => f.contents).join('\n');
      expect(sv, isNot(contains('\$fatal')));
      expect(sv, contains('bus_r1_ARVALID'));
    });
  }
}
