import 'package:rohd/rohd.dart';
import 'package:harbor/harbor.dart';
import 'package:test/test.dart';

HarborDeviceContext _ctx({
  HarborBoard? board,
  HarborDeviceTarget? target = const HarborSimTarget(),
  HarborFabricKind fabric = HarborFabricKind.wishbone,
  int fabricHz = 50000000,
  Map<String, int> clocks = const {},
  int? dmaOutstanding,
  int dmaBurstBeats = 16,
  List<BusAddressRange>? dmaTargetRanges,
}) => HarborDeviceContext.fromValues(
  dmaOutstanding: dmaOutstanding,
  dmaBurstBeats: dmaBurstBeats,
  dmaTargetRanges: dmaTargetRanges,
  board: board,
  target: target,
  fabricHz: fabricHz,
  fabric: fabric,
  busAddressWidth: 32,
  busDataWidth: 32,
  clocks: clocks,
);

HarborDeviceSpec _spec(
  HarborDeviceSet set,
  String text, [
  HarborDeviceContext? ctx,
]) {
  final issues = <HarborDeviceIssue>[];
  final specs = set.parseAll([text], ctx ?? _ctx(), issues);
  expect(issues, isEmpty);
  return specs.single;
}

List<HarborDeviceIssue> _parseIssues(
  HarborDeviceSet set,
  String text,
  HarborDeviceContext ctx,
) {
  final issues = <HarborDeviceIssue>[];
  set.parseAll([text], ctx, issues);
  return issues;
}

HarborDevice _device(HarborDeviceSet set, String type) =>
    set.devices.firstWhere((d) => d.type == type);

HarborBoard _board({
  HarborSdCardDetect? cd,
  bool? cdBroken,
  Map<String, Map<String, String>>? ifaces,
  HarborEthPhy? phy,
}) => HarborBoard(
  name: 'test-board',
  vendor: HarborFpgaVendor.openXc7,
  device: 'xc7s50',
  package: 'csga324',
  oscillatorHz: 100000000,
  pins: const {},
  sdCardDetect: cd,
  sdCardDetectBroken: cdBroken,
  interfaces: ifaces ?? const {},
  ethernetPhy: phy,
);

void main() {
  final set = HarborDeviceSet.standard();
  _sdPowerTests();

  test('the standard set has the io devices', () {
    expect(
      set.devices.map((d) => d.type),
      containsAll(['spi', 'i2c', 'sdio', 'ethernet']),
    );
  });

  group('defaults', () {
    test('sizes and interrupts', () {
      expect(_device(set, 'ethernet').needsAddress, isTrue);
      for (final t in ['spi', 'i2c', 'sdio', 'ethernet']) {
        final s = _spec(set, '$t:0x1000');
        expect(_device(set, t).interrupts(s), 1, reason: t);
      }
    });

    test('outstanding follows the target and the fabric', () {
      expect(
        _parseIssues(set, 'spi:0x1000:outstanding=2', _ctx()),
        hasLength(1),
      );
      expect(_spec(set, 'sdio:0x1000').get<int>('outstanding'), 1);
      expect(_spec(set, 'ethernet:0x1000').get<int>('outstanding'), 1);
      final wide = _ctx(dmaOutstanding: 6);
      expect(_spec(set, 'ethernet:0x1000', wide).get<int>('outstanding'), 6);
      final s7 = HarborDeviceTarget.parse(
        'spartan7:xc7s50:csga324',
        frequency: 50000000,
      );
      final ctx = _ctx(target: s7, fabric: HarborFabricKind.axi4);
      expect(_spec(set, 'sdio:0x1000', ctx).get<int>('outstanding'), 4);
      expect(
        _spec(set, 'sdio:0x1000:outstanding=4', ctx).get<int>('outstanding'),
        4,
      );
      expect(_parseIssues(set, 'sdio:0x1000:outstanding=9', ctx), isNotEmpty);
    });

    test('cd comes from the board fact', () {
      expect(_spec(set, 'sdio:0x1000').get<String>('cd'), 'high');
      final none = _ctx(board: _board());
      expect(_spec(set, 'sdio:0x1000', none).get<String>('cd'), 'high');
      for (final cd in HarborSdCardDetect.values) {
        final ctx = _ctx(board: _board(cd: cd));
        expect(_spec(set, 'sdio:0x1000', ctx).get<String>('cd'), cd.name);
      }
      expect(_parseIssues(set, 'sdio:0x1000:cd=sideways', _ctx()), isNotEmpty);
      expect(_parseIssues(set, 'sdio:0x1000:cd=broken', _ctx()), isNotEmpty);
      expect(_spec(set, 'sdio:0x1000').get<bool>('cdbroken'), isFalse);
    });

    test('ethernet phy comes from the board', () {
      final ctx = _ctx(board: HarborBoard.get('kc705'));
      expect(_spec(set, 'ethernet:0x1000', ctx).get<String>('phy'), 'gmii');
      expect(_spec(set, 'ethernet:0x1000:phy=mii').get<String>('phy'), 'mii');
    });
  });

  group('check', () {
    test('an ecp5 spi with no iface needs a pin for each pad', () {
      final board = HarborBoard.get('ulx3s-85f');
      HarborDeviceContext ctx(Map<String, String> pins) => _ctx(
        board: board,
        target: board.fpgaTarget(
          pins: const [],
          frequency: 25000000,
          extraPins: pins,
        ),
      );
      List<HarborDeviceIssue> issues(HarborDeviceContext c) =>
          set.check([_spec(set, 'spi:0x1000', c)], c);
      final some = issues(ctx(const {'spi0_miso': 'A1', 'spi0_cs': 'A2'}));
      expect(some, hasLength(1));
      expect(some.single.message, contains('spi0_mosi, spi0_sck'));
      expect(some.single.message, isNot(contains('spi0_miso')));
      expect(
        issues(
          ctx(const {
            'spi0_cs': 'A1',
            'spi0_mosi': 'A2',
            'spi0_miso': 'A3',
            'spi0_sck': 'A4',
          }),
        ),
        isEmpty,
      );
    });

    test('spi iface needs a board interface with every role', () {
      final good = {
        'pmod@ja': {'cs': 'A1', 'mosi': 'A2', 'miso': 'A3', 'sck': 'A4'},
      };
      final ctx = _ctx(board: _board(ifaces: good));
      expect(_parseIssues(set, 'spi:0x1000:iface=pmod@ja', ctx), isEmpty);
      expect(_parseIssues(set, 'spi:0x1000:iface=pmod@jb', ctx), hasLength(1));
      expect(
        _parseIssues(set, 'spi:0x1000:iface=pmod@ja', _ctx()),
        hasLength(1),
      );
      final partial = _ctx(
        board: _board(
          ifaces: {
            'pmod@ja': {'cs': 'A1', 'mosi': 'A2'},
          },
        ),
      );
      expect(
        _parseIssues(set, 'spi:0x1000:iface=pmod@ja', partial),
        hasLength(1),
      );
    });

    test('samplefall above the limit is an issue', () {
      final dev = _device(set, 'sdio');
      List<HarborDeviceIssue> at(int hz) {
        final ctx = _ctx(fabricHz: hz);
        return dev.check(_spec(set, 'sdio:0x1000:samplefall=1', ctx), ctx);
      }

      final over = at(100000000);
      expect(over, hasLength(1));
      expect(over.single.message, contains('sampleReadOnFall'));
      expect(over.single.message, contains('12500000'));
      expect(at(25000000), isEmpty);
      expect(at(100000000).single.key, 'samplefall');
      final ctx = _ctx(fabricHz: 100000000);
      expect(dev.check(_spec(set, 'sdio:0x1000', ctx), ctx), isEmpty);
    });

    test('an explicit cd against the board fact is an issue', () {
      final ctx = _ctx(board: _board(cd: HarborSdCardDetect.low));
      final s = _spec(set, 'sdio:0x1000', ctx);
      expect(_device(set, 'sdio').check(s, ctx), isEmpty);
      final off = HarborDeviceSpec(
        name: 'sdio0',
        type: 'sdio',
        address: 0x1000,
        values: {...s.values, 'cd': 'high'},
      );
      expect(_device(set, 'sdio').check(off, ctx), hasLength(1));
    });

    test('ethernet needs a phy and a target', () {
      final noPhy = _spec(set, 'ethernet:0x1000');
      expect(noPhy.get<String?>('phy'), isNull);
      expect(_device(set, 'ethernet').check(noPhy, _ctx()), hasLength(1));
      final s = _spec(set, 'ethernet:0x1000:phy=gmii,tx-clock=eth_tx');
      expect(_device(set, 'ethernet').check(s, _ctx()), isEmpty);
      expect(
        _device(set, 'ethernet').check(s, _ctx(target: null)),
        hasLength(1),
      );
    });

    test('ethernet needs the clock keys of the phy', () {
      final dev = _device(set, 'ethernet');
      final gmii = _spec(set, 'ethernet:0x1000:phy=gmii');
      expect(dev.check(gmii, _ctx()).single.key, 'tx-clock');
      final rgmii = _spec(set, 'ethernet:0x1000:phy=rgmii,tx-clock=a');
      expect(dev.check(rgmii, _ctx()).single.key, 'tx90-clock');
      expect(dev.check(_spec(set, 'ethernet:0x1000:phy=mii'), _ctx()), isEmpty);
      final s7 = HarborDeviceTarget.parse(
        'spartan7:xc7s50:csga324',
        frequency: 50000000,
      );
      final kc = _spec(set, 'ethernet:0x1000:phy=gmii,tx-clock=a');
      expect(dev.check(kc, _ctx(target: s7)), isEmpty);
      final kcBoard = _ctx(board: HarborBoard.get('kc705'), target: s7);
      expect(dev.check(kc, kcBoard), isEmpty);
    });

    test('rgmii-delay selects who adds the delays', () {
      final dev = _device(set, 'ethernet');
      final nexys = _ctx(board: HarborBoard.get('nexys-video'));
      final phy = _spec(set, 'ethernet:0x1000:tx-clock=a', nexys);
      expect(phy.get<String?>('rgmii-delay'), 'phy');
      expect(dev.check(phy, nexys), isEmpty);
      final withTx90 = _spec(
        set,
        'ethernet:0x1000:tx-clock=a,tx90-clock=b',
        nexys,
      );
      final issue = dev.check(withTx90, nexys).single;
      expect(issue.key, 'tx90-clock');
      expect(issue.message, contains('no clk125_90'));
      final ax = _ctx(board: HarborBoard.get('ax7203'));
      expect(
        _spec(
          set,
          'ethernet:0x1000:tx-clock=a,tx90-clock=b',
          ax,
        ).get<String?>('rgmii-delay'),
        'mac',
      );
      final mii = _ctx(board: _board(phy: HarborEthPhy.mii));
      final onMii = _spec(set, 'ethernet:0x1000:rgmii-delay=phy', mii);
      expect(dev.check(onMii, mii).single.key, 'rgmii-delay');
    });

    test('a gmii board other than the kc705 has no known delay taps', () {
      final dev = _device(set, 'ethernet');
      final other = _ctx(board: _board(phy: HarborEthPhy.gmii));
      final s = _spec(set, 'ethernet:0x1000:tx-clock=a', other);
      final issues = dev.check(s, other);
      expect(issues.single.key, 'phy');
      expect(issues.single.message, contains('no gmii delay taps'));
      final kc = _ctx(board: HarborBoard.get('kc705'));
      expect(
        dev.check(_spec(set, 'ethernet:0x1000:tx-clock=a', kc), kc),
        isEmpty,
      );
    });

    test('ethernet phy against the board fact is an issue', () {
      final ctx = _ctx(board: HarborBoard.get('kc705'));
      final s = _spec(
        set,
        'ethernet:0x1000:phy=rgmii,tx-clock=a,tx90-clock=b',
        ctx,
      );
      expect(_device(set, 'ethernet').check(s, ctx), hasLength(1));
    });
  });

  group('build', () {
    HarborDeviceParts build(String text, [HarborDeviceContext? ctx]) {
      final c = ctx ?? _ctx();
      final spec = _spec(set, text, c);
      return _device(set, spec.type).build(spec, c);
    }

    test('spi has a master only with dma', () {
      final plain = build('spi:0x1000');
      expect(plain.peripheral, isA<HarborSpiController>());
      expect(plain.masters, isEmpty);
      expect(plain.pins, hasLength(4));
      final dma = build('spi:0x1000:dma=1');
      expect(dma.masters, hasLength(1));
      expect(dma.masters.single.busInterfaceName, 'dma');
      expect(dma.masters.single.channel, 'dma');
      expect(
        build('spi:0x1000:dma=1,dmashared=1').masters.single.channel,
        'primary',
      );
    });

    test('spi iface gives four pins named like genip', () {
      final ctx = _ctx(
        board: _board(
          ifaces: {
            'pmod@ja': {'cs': 'A1', 'mosi': 'A2', 'miso': 'A3', 'sck': 'A4'},
          },
        ),
      );
      final parts = build('s=spi:0x1000:iface=pmod@ja', ctx);
      expect(
        {for (final p in parts.pins) p.port: p.pad},
        {
          'spi_cs_n': 's_cs',
          'spi_mosi': 's_mosi',
          'spi_miso': 's_miso',
          'spi_clk': 's_sck',
        },
      );
    });

    test('spi gives the same four pins with no iface', () {
      final asic = HarborAsicTarget(
        provider: Gf180mcuProvider(pdkRoot: '/pdk/gf180mcuD'),
        topCell: 't',
      );
      for (final target in [asic, const HarborSimTarget(), null]) {
        final parts = build('s=spi:0x1000', _ctx(target: target));
        expect(
          {for (final p in parts.pins) p.port: p.pad},
          {
            'spi_cs_n': 's_cs',
            'spi_mosi': 's_mosi',
            'spi_miso': 's_miso',
            'spi_clk': 's_sck',
          },
        );
      }
    });

    test('i2c gives split pins with no fpga target', () {
      for (final target in [const HarborSimTarget(), null]) {
        final parts = build('i2c:0x1000', _ctx(target: target));
        final i2c = parts.peripheral! as HarborI2cController;
        expect(i2c.pads, isFalse);
        expect(parts.clockDomain, isNull);
        expect(
          {for (final p in parts.pins) p.port: p.pad},
          {
            'scl_in': 'i2c0_scl_in',
            'scl_out': 'i2c0_scl_out',
            'scl_oe': 'i2c0_scl_oe',
            'sda_in': 'i2c0_sda_in',
            'sda_out': 'i2c0_sda_out',
            'sda_oe': 'i2c0_sda_oe',
          },
        );
      }
    });

    test('i2c on an fpga target has open-drain inout pads', () {
      final s7 = HarborDeviceTarget.parse(
        'spartan7:xc7s50:csga324',
        frequency: 50000000,
      );
      final parts = build('i2c:0x1000', _ctx(target: s7));
      final i2c = parts.peripheral! as HarborI2cController;
      expect(i2c.pads, isTrue);
      expect(i2c.inOuts.keys, containsAll(['scl', 'sda']));
      expect(i2c.inputs.keys, isNot(contains('scl_in')));
      expect(
        {for (final p in parts.pins) p.port: p.pad},
        {'scl': 'i2c0_scl', 'sda': 'i2c0_sda'},
      );
    });

    test('i2c takes the clock domain and its rate', () {
      final ctx = _ctx(clocks: {'periph': 25000000});
      final parts = build('i2c:0x1000:clock=periph', ctx);
      final i2c = parts.peripheral! as HarborI2cController;
      expect(parts.clockDomain, 'periph');
      expect(i2c.clockFrequency, 25000000);
      expect(i2c.inputs.keys, contains('fabric_clk'));
    });

    Future<String> i2cSv(HarborDeviceTarget? target) async {
      final parts = build('i2c:0x1000', _ctx(target: target));
      final m = parts.peripheral!;
      await m.build();
      return SynthBuilder(m, SystemVerilogSynthesizer()).synthesisResults
          .expand((r) => r.toSynthFileContents())
          .map((f) => f.contents)
          .join('\n');
    }

    test('the split i2c pins drive 0 and take the oe registers', () async {
      final sv = await i2cSv(null);
      for (final l in ['scl', 'sda']) {
        expect(sv, contains("assign ${l}_out = 1'h0;"), reason: l);
        expect(sv, contains('assign ${l}_oe = ${l}_oe_reg;'), reason: l);
        expect(sv, isNot(contains(RegExp('assign ${l}_out = (?!1\'h0;)'))));
      }
      expect(sv, isNot(contains('HarborOpenDrainPad')));
    });

    test('the i2c fpga pads are open-drain pads on the oe registers', () async {
      final s7 = HarborDeviceTarget.parse(
        'spartan7:xc7s50:csga324',
        frequency: 50000000,
      );
      final sv = await i2cSv(s7);
      for (final l in ['scl', 'sda']) {
        expect(sv, contains('assign ${l}_drive = ${l}_oe_reg;'), reason: l);
        expect(
          sv,
          contains('HarborOpenDrainPad  ${l}_pad(.oe(${l}_drive),.pad($l));'),
          reason: l,
        );
      }
      expect(
        RegExp(r'HarborOpenDrainPad\s+\w+\(').allMatches(sv),
        hasLength(2),
      );
      expect(sv, contains("assign pad = oe ? 1'b0 : 1'bz;"));
    });

    test('an arbitrated i2c controller has no pads', () {
      expect(
        () => HarborI2cController(
          baseAddress: 0x1000,
          arbitrated: true,
          pads: true,
        ),
        throwsArgumentError,
      );
    });

    test('sdio has a master only with dma and exposes the sd pads', () {
      final plain = build('sdio:0x1000');
      expect(plain.peripheral, isA<HarborSdioController>());
      expect(plain.masters, isEmpty);
      expect(plain.pins.map((p) => p.port), contains('sd_cmd_out'));
      final dma = build('sdio:0x1000:dma=1,outstanding=3');
      expect(dma.masters, hasLength(1));
      final m = dma.masters.single;
      expect(m.busInterfaceName, 'dma');
      expect(m.memory, isTrue);
      expect(m.outstanding, 3);
      expect(m.pipeline, isTrue);
    });

    test('sdio on an fpga target uses the bidirectional pads', () {
      final s7 = HarborDeviceTarget.parse(
        'spartan7:xc7s50:csga324',
        frequency: 50000000,
      );
      final parts = build('sdio:0x1000', _ctx(target: s7));
      expect(
        parts.pins.map((p) => p.pad),
        containsAll(['sdio0_sd_clk', 'sdio0_sd_cmd', 'sdio0_sd_dat3']),
      );
    });

    test('sdio takes the config from the keys', () {
      final ctx = _ctx(
        board: _board(cd: HarborSdCardDetect.low),
        fabricHz: 20000000,
      );
      final parts = build('sdio:0x1000:samplefall=1', ctx);
      final sdio = parts.peripheral! as HarborSdioController;
      expect(sdio.config.sampleReadOnFall, isTrue);
      expect(sdio.config.cardDetectActiveLow, isTrue);
      expect(sdio.config.cardDetectBroken, isFalse);
      expect(sdio.config.maxBusWidth, HarborSdioBusWidth.four);
    });

    test('an explicit cdbroken against the board fact is an issue', () {
      final ctx = _ctx(board: _board(cdBroken: true));
      final s = _spec(set, 'sdio:0x1000', ctx);
      expect(s.get<bool>('cdbroken'), isTrue);
      expect(_device(set, 'sdio').check(s, ctx), isEmpty);
      final off = HarborDeviceSpec(
        name: 'sdio0',
        type: 'sdio',
        address: 0x1000,
        values: {...s.values, 'cdbroken': false},
      );
      final issues = _device(set, 'sdio').check(off, ctx);
      expect(issues, hasLength(1));
      expect(issues.single.key, 'cdbroken');
    });

    test('sdio keeps the polarity when the card detect is broken', () {
      final sdio =
          build(
                'sdio:0x1000',
                _ctx(board: HarborBoard.get('kc705')),
              ).peripheral!
              as HarborSdioController;
      expect(sdio.config.cardDetectActiveLow, isTrue);
      expect(sdio.config.cardDetectBroken, isTrue);
      final plain = HarborSdioController(baseAddress: 0x1000);
      expect(sdio.definitionName, isNot(equals(plain.definitionName)));
    });

    test('sdio cd=low alone does not mark the card detect broken', () {
      final sdio =
          build('sdio:0x1000:cd=low').peripheral! as HarborSdioController;
      expect(sdio.config.cardDetectActiveLow, isTrue);
      expect(sdio.config.cardDetectBroken, isFalse);
    });

    test('sdio cdbroken alone keeps the polarity high', () {
      final sdio =
          build('sdio:0x1000:cdbroken=1').peripheral! as HarborSdioController;
      expect(sdio.config.cardDetectBroken, isTrue);
      expect(sdio.config.cardDetectActiveLow, isFalse);
    });

    test('the dma facts of the context reach the masters', () {
      const ranges = [BusAddressRange(0x80000000, 0x1000)];
      final ctx = _ctx(
        dmaOutstanding: 3,
        dmaBurstBeats: 1,
        dmaTargetRanges: ranges,
      );
      final sdio = build('sdio:0x1000:dma=1', ctx);
      expect(sdio.masters.single.outstanding, 3);
      expect(sdio.masters.single.targetRanges, ranges);
      expect((sdio.peripheral! as HarborSdioController).dmaBurstBeats, 1);
      expect(build('sdio:0x1000', ctx).masters, isEmpty);
      expect(build('spi:0x1000:dma=1', ctx).masters.single.outstanding, isNull);
      expect(
        build('spi:0x1000:dma=1', ctx).masters.single.targetRanges,
        ranges,
      );
      final eth = build('ethernet:0x1000:phy=mii', ctx);
      expect(eth.masters.single.outstanding, 3);
      expect(eth.masters.single.channel, 'dma');
      expect(eth.masters.single.targetRanges, ranges);
      expect(eth.extra, isNotNull);
      expect(
        build('ethernet:0x1000:phy=mii,dmashared=1').masters.single.channel,
        'primary',
      );
    });

    test('ethernet on kc705 uses the kc705 config', () {
      final ctx = _ctx(board: HarborBoard.get('kc705'));
      final parts = build('ethernet:0x1000', ctx);
      final mac = parts.peripheral! as HarborEthernetMac;
      expect(mac.config.phyAddress, 7);
      expect(mac.config.phy, HarborEthPhy.gmii);
      expect(parts.masters, hasLength(1));
      expect(parts.masters.single.busInterfaceName, 'dma');
      expect(parts.masters.single.memory, isTrue);
      expect(parts.pins.map((p) => p.pad), contains('ethernet0_rst_n'));
      expect(parts.pins.map((p) => p.port), contains('gmii_txd'));
    });

    test('ethernet builds from the phy kind elsewhere', () {
      for (final phy in HarborEthPhy.values) {
        final parts = build('ethernet:0x1000:phy=${phy.name}');
        final mac = parts.peripheral! as HarborEthernetMac;
        expect(mac.config.phy, phy);
        expect(parts.pins.map((p) => p.port), contains('mdc'));
      }
    });
  });

  group('apply ethernet clocks', () {
    HarborSoC socWith(List<String> names) {
      final soc = HarborSoC(name: 'eth', compatible: 'test,eth');
      for (final n in names) {
        soc.addClockDomainFromNet(
          HarborClockConfig.fixed(name: n, frequency: 125000000),
          soc.addInput('${n}_in', Logic()),
        );
      }
      return soc;
    }

    HarborEthernetMac applyEth(
      HarborSoC soc,
      String text,
      HarborDeviceContext ctx,
    ) {
      final specs = set.parseAll([text], ctx, []);
      set.apply(soc, specs, ctx);
      return soc.peripherals.whereType<HarborEthernetMac>().single;
    }

    test('gmii wires clk125 and takes the SoC IDELAYCTRL', () {
      final s7 = HarborDeviceTarget.parse(
        'kintex7:xc7k325t:ffg900',
        frequency: 50000000,
      );
      final ctx = _ctx(
        board: HarborBoard.get('kc705'),
        target: s7,
        clocks: {'eth_tx': 125000000},
      );
      final soc = socWith(['eth_tx']);
      final mac = applyEth(soc, 'ethernet:0x1000:tx-clock=eth_tx', ctx);
      expect(soc.masters.single.name, mac.name);
      expect(_driver(mac, 'clk125'), soc.clockDomain('eth_tx')!.clk);
      expect(mac.inputs.containsKey('clk200'), isFalse);
      expect(mac.idelayRefMhz, 200);
      expect(mac.ownIdelayCtrl, isFalse);
      expect(mac.inputs, contains(HarborIdelayCtrlUser.rdyPort));
      expect(mac.outputs, contains(HarborIdelayCtrlUser.rstPort));
    });

    test('rgmii wires clk125_90', () {
      final ctx = _ctx(
        board: HarborBoard.get('ax7203'),
        clocks: {'tx': 125000000, 'tx90': 125000000},
      );
      final soc = socWith(['tx', 'tx90']);
      final mac = applyEth(
        soc,
        'ethernet:0x1000:tx-clock=tx,tx90-clock=tx90',
        ctx,
      );
      expect(_driver(mac, 'clk125'), soc.clockDomain('tx')!.clk);
      expect(_driver(mac, 'clk125_90'), soc.clockDomain('tx90')!.clk);
      expect(mac.inputs.containsKey('clk200'), isFalse);
    });

    test('nexys-video builds an rgmii MAC with the phy delays', () {
      final board = HarborBoard.get('nexys-video');
      final ctx = _ctx(
        board: board,
        target: board.fpgaTarget(),
        clocks: {'tx': 125000000},
      );
      final soc = socWith(['tx']);
      final mac = applyEth(soc, 'ethernet:0x1000:phy=rgmii,tx-clock=tx', ctx);
      expect(_driver(mac, 'clk125'), soc.clockDomain('tx')!.clk);
      expect(mac.inputs.containsKey('clk125_90'), isFalse);
      expect(mac.inputs.containsKey('clk200'), isFalse);
      expect(mac.dtNode.properties['phy-mode'], 'rgmii-id');
      expect(mac.dtNode.properties.containsKey('phy-handle'), isFalse);
      // The RTL8211E window needs RX delay taps on the shared IDELAYCTRL.
      expect(mac.config.rgmiiRxDelayTaps, 12);
      expect(mac.config.rgmiiRxSetupNs, 1.2);
      expect(mac.config.rgmiiRxHoldNs, 1.2);
      expect(mac.idelayRefMhz, 200);
      expect(mac.ownIdelayCtrl, isFalse);
      expect(mac.outputs, contains(HarborIdelayCtrlUser.rstPort));
      expect(mac.inputs, isNot(contains(HarborIdelayCtrlUser.rdyPort)));
    });

    test('nexys-video keeps its rx window in mac mode, a sim has no taps', () {
      final board = HarborBoard.get('nexys-video');
      final fpga = _ctx(
        board: board,
        target: board.fpgaTarget(),
        clocks: {'tx': 125000000, 'tx90': 125000000},
      );
      final mac = applyEth(
        socWith(['tx', 'tx90']),
        'ethernet:0x1000:rgmii-delay=mac,tx-clock=tx,tx90-clock=tx90',
        fpga,
      );
      expect(mac.config.txClockShift, isTrue);
      expect(mac.config.rgmiiRxDelayTaps, 12);
      expect(mac.config.rgmiiRxSetupNs, 1.2);
      final sim = applyEth(
        socWith(['tx']),
        'ethernet:0x1000:tx-clock=tx',
        _ctx(board: board, clocks: {'tx': 125000000}),
      );
      expect(sim.config.rgmiiRxDelayTaps, 0);
      expect(sim.outputs, isNot(contains(HarborIdelayCtrlUser.rstPort)));
    });

    test('other rgmii boards keep no taps and the default window', () {
      final ctx = _ctx(
        board: HarborBoard.get('ax7203'),
        target: HarborBoard.get('ax7203').fpgaTarget(),
        clocks: {'tx': 125000000, 'tx90': 125000000},
      );
      final mac = applyEth(
        socWith(['tx', 'tx90']),
        'ethernet:0x1000:tx-clock=tx,tx90-clock=tx90',
        ctx,
      );
      expect(mac.config.rgmiiRxDelayTaps, 0);
      expect(mac.config.rgmiiRxSetupNs, isNull);
      expect(mac.outputs, isNot(contains(HarborIdelayCtrlUser.rstPort)));
    });

    test('rgmii-delay=mac on nexys-video needs tx90-clock', () {
      final ctx = _ctx(board: HarborBoard.get('nexys-video'));
      final s = _spec(set, 'ethernet:0x1000:rgmii-delay=mac,tx-clock=a', ctx);
      expect(_device(set, 'ethernet').check(s, ctx).single.key, 'tx90-clock');
    });

    test('a missing domain throws', () {
      final ctx = _ctx(
        board: HarborBoard.get('ax7203'),
        clocks: {'tx': 125000000},
      );
      expect(
        () => applyEth(
          socWith(['tx']),
          'ethernet:0x1000:tx-clock=tx,tx90-clock=nope',
          ctx,
        ),
        throwsStateError,
      );
    });
  });
  group('clock names and windows', () {
    test('an unknown clock name is an issue for every device with a clock', () {
      final ctx = _ctx(
        board: HarborBoard.get('ax7203'),
        clocks: {'known': 100000000},
      );
      final cases = {
        'sdio:0x1000:clock=nope': 'clock',
        'ethernet:0x1000:tx-clock=nope,tx90-clock=known': 'tx-clock',
        'ethernet:0x1000:tx-clock=known,tx90-clock=nope': 'tx90-clock',
      };
      for (final MapEntry(key: text, value: key) in cases.entries) {
        final specs = set.parseAll([text], ctx, []);
        final issues = set.check(specs, ctx);
        expect(issues.map((i) => i.key), contains(key), reason: text);
      }
      final ok = set.parseAll(['sdio:0x1000:clock=known'], ctx, []);
      expect(set.check(ok, ctx), isEmpty);
    });

    test('a clock key that the MAC has no input for is an issue', () {
      final ctx = _ctx(clocks: {'a': 125000000});
      final specs = set.parseAll(
        ['ethernet:0x1000:phy=mii,tx-clock=a'],
        ctx,
        [],
      );
      final issues = set.check(specs, ctx);
      expect(issues.single.key, 'tx-clock');
      expect(issues.single.message, contains('clk125'));
    });

    test('the ethernet window takes part in the overlap check', () {
      final ctx = _ctx();
      final specs = set.parseAll(
        ['ethernet:0x1000:phy=mii', 'spi:0x1800'],
        ctx,
        [],
      );
      expect(specs.first.size, 0x1000);
      final issues = set.check(specs, ctx);
      expect(issues.single.key, 'address');
      expect(issues.single.message, contains('ethernet0'));
    });
  });

  group('other fabrics', () {
    for (final fabric in [HarborFabricKind.axi4, HarborFabricKind.tilelink]) {
      test('${fabric.name} builds spi, sdio and ethernet', () {
        final ctx = _ctx(fabric: fabric);
        for (final text in [
          'spi:0x1000:dma=1',
          'sdio:0x2000:dma=1',
          'ethernet:0x3000:phy=mii',
        ]) {
          final spec = _spec(set, text, ctx);
          final parts = _device(set, spec.type).build(spec, ctx);
          expect(parts.peripheral, isNotNull, reason: text);
          expect(parts.masters, hasLength(1), reason: text);
        }
      });
    }
  });
}

Logic? _driver(HarborEthernetMac mac, String port) =>
    mac.input(port).srcConnection!.srcConnections.firstOrNull;

void _sdPowerTests() {
  final set = HarborDeviceSet.standard();

  group('sdio card power switch', () {
    test('the board fact gives the power key', () {
      expect(_spec(set, 'sdio:0x1000').get<String>('power'), 'none');
      final low = _ctx(board: _powerBoard(activeLow: true));
      expect(_spec(set, 'sdio:0x1000', low).get<String>('power'), 'low');
      final high = _ctx(board: _powerBoard(activeLow: false));
      expect(_spec(set, 'sdio:0x1000', high).get<String>('power'), 'high');
      final nexys = _ctx(board: HarborBoard.get('nexys-video'));
      expect(_spec(set, 'sdio:0x1000', nexys).get<String>('power'), 'low');
    });

    test('a key that differs from the board fact is an issue', () {
      final ctx = _ctx(board: _powerBoard(activeLow: true));
      final s = _spec(set, 'sdio:0x1000:power=high', ctx);
      expect(_device(set, 'sdio').check(s, ctx), hasLength(1));
      expect(_parseIssues(set, 'sdio:0x1000:power=up', ctx), isNotEmpty);
    });

    test('the config follows the key and the pad is the board pin', () {
      final ctx = _ctx(board: _powerBoard(activeLow: true));
      final parts = _device(
        set,
        'sdio',
      ).build(_spec(set, 'sdio:0x1000', ctx), ctx);
      final sdio = parts.peripheral! as HarborSdioController;
      expect(sdio.config.cardPowerSwitch, isTrue);
      expect(sdio.config.cardPowerActiveLow, isTrue);
      expect(sdio.outputs, contains('sd_power'));
      final pin = parts.pins.singleWhere((p) => p.port == 'sd_power');
      expect(pin.pad, 'sd_pwr_pin');
    });

    test('a board with no switch has no power pin or output', () {
      final ctx = _ctx(board: _board());
      final parts = _device(
        set,
        'sdio',
      ).build(_spec(set, 'sdio:0x1000', ctx), ctx);
      final sdio = parts.peripheral! as HarborSdioController;
      expect(sdio.config.cardPowerSwitch, isFalse);
      expect(sdio.outputs, isNot(contains('sd_power')));
      expect(parts.pins.map((p) => p.port), isNot(contains('sd_power')));
    });

    test('the nexys-video top drives sd_reset', () {
      final ctx = _ctx(board: HarborBoard.get('nexys-video'));
      final specs = [_spec(set, 'sdio:0x1000', ctx)];
      final soc = HarborSoC(name: 't', compatible: 't');
      set.apply(soc, specs, ctx);
      final sdio = soc.peripherals.single as HarborSdioController;
      expect(sdio.config.cardPowerSwitch, isTrue);
      expect(sdio.config.cardPowerActiveLow, isTrue);
      expect(soc.exposedPinsOf(sdio)['sd_power'], 'sd_reset');
    });
  });
}

HarborBoard _powerBoard({required bool activeLow}) => HarborBoard(
  name: 'power-board',
  vendor: HarborFpgaVendor.openXc7,
  device: 'xc7s50',
  package: 'csga324',
  oscillatorHz: 100000000,
  pins: const {},
  sdPowerSwitch: HarborSdPowerSwitch(pin: 'sd_pwr_pin', activeLow: activeLow),
);
