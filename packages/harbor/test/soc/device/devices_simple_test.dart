import 'package:harbor/harbor.dart';
import 'package:test/test.dart';

HarborDeviceContext _ctx({
  HarborFabricKind fabric = HarborFabricKind.wishbone,
  HarborDeviceTarget? target,
  Map<String, int> clocks = const {},
  Iterable<HarborDeviceSpec> devices = const [],
}) => HarborDeviceContext.fromValues(
  fabricHz: 50000000,
  fabric: fabric,
  busAddressWidth: 32,
  busDataWidth: 32,
  target: target,
  clocks: clocks,
  devices: devices,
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

HarborDevice _device(HarborDeviceSet set, String type) =>
    set.devices.firstWhere((d) => d.type == type);

Set<String> _ports(HarborDeviceParts p) => {
  ...p.peripheral!.inputs.keys,
  ...p.peripheral!.outputs.keys,
};

const _busPrefix = {
  HarborFabricKind.wishbone: 'bus_CYC',
  HarborFabricKind.axi4: 'bus_AWVALID',
};

void main() {
  final set = HarborDeviceSet.standard();

  test('the standard set has the simple devices', () {
    expect(
      set.devices.map((d) => d.type),
      containsAll([
        'sram',
        'uart',
        'clint',
        'plic',
        'gpio',
        'reset',
        'watchdog',
        'unit-id',
        'trng',
      ]),
    );
  });

  group('defaults', () {
    test('sizes', () {
      expect(_spec(set, 'uart:0x1000').size, 0x1000);
      expect(_spec(set, 'clint:0x2000000').size, 0x10000);
      expect(_spec(set, 'plic:0xc000000').size, 0x4000000);
      expect(_spec(set, 'gpio:0x3000').size, 0x1000);
      expect(_spec(set, 'reset:0x4000').size, 0x1000);
      expect(_spec(set, 'watchdog:0x5000').size, 0x1000);
      expect(_spec(set, 'unit-id:0x6000').size, 0x1000);
      expect(_spec(set, 'sram:0x80000000').size, isNull);
    });

    test('params', () {
      expect(_spec(set, 'plic:0xc000000').get<int>('sources'), 1);
      expect(_spec(set, 'gpio:0x3000').get<int>('pins'), 8);
      expect(_spec(set, 'uart:0x1000').clock, isNull);
    });

    test('plic sources sum the interrupts of the context devices', () {
      final uart = _spec(set, 'uart:0x1000');
      final gpio = _spec(set, 'gpio:0x3000');
      final clint = _spec(set, 'clint:0x2000000');
      final ctx = _ctx(devices: [uart, gpio, clint]);
      expect(_spec(set, 'plic:0xc000000', ctx).get<int>('sources'), 3);
    });

    test('unit-id gets an underscore name', () {
      expect(_spec(set, 'unit-id:0x6000').name, 'unit_id0');
    });

    test('plic sources and gpio pins have limits', () {
      final issues = <HarborDeviceIssue>[];
      set.parseAll(
        ['plic:0x0:sources=0', 'plic:0x0:sources=1024', 'gpio:0x0:pins=33'],
        _ctx(),
        issues,
      );
      expect(issues, hasLength(3));
    });
  });

  group('check', () {
    test('sram needs a size', () {
      final s = _spec(set, 'sram:0x80000000');
      expect(_device(set, 'sram').check(s, _ctx()).single.message, isNotEmpty);
      final ok = _spec(set, 'sram:0x80000000:4K');
      expect(_device(set, 'sram').check(ok, _ctx()), isEmpty);
    });

    test('a second reset gives an issue', () {
      final a = _spec(set, 'a=reset:0x1000');
      final b = _spec(set, 'b=reset:0x2000');
      final issues = set.check([a, b], _ctx());
      expect(issues.single.device, 'b');
      expect(set.check([a], _ctx()), isEmpty);
      expect(_device(set, 'reset').check(a, _ctx()), isEmpty);
    });

    test('a watchdog needs a reset device', () {
      final w = _spec(set, 'watchdog:0x1000');
      final r = _spec(set, 'reset:0x2000');
      expect(set.check([w], _ctx()).single.device, 'watchdog0');
      expect(set.check([w, r], _ctx()), isEmpty);
      expect(_device(set, 'watchdog').check(w, _ctx()), isEmpty);
    });

    test('a watchdog check with no watchdog in the devices has no issue', () {
      final w = _spec(set, 'watchdog:0x1000');
      final r = _spec(set, 'reset:0x2000');
      expect(_device(set, 'watchdog').check(w, _ctx(devices: [r])), isEmpty);
    });

    test('a second watchdog gives an issue', () {
      final a = _spec(set, 'a=watchdog:0x1000');
      final b = _spec(set, 'b=watchdog:0x2000');
      final r = _spec(set, 'reset:0x3000');
      expect(set.check([a, b, r], _ctx()).single.device, 'b');
    });

    test('trng needs a target with ring cells and a 0x10 window', () {
      final t = _spec(set, 'trng:0x7000');
      expect(t.size, 0x10);
      expect(t.get<int>('interval'), 256);
      final device = _device(set, 'trng');
      expect(device.check(t, _ctx()).single.device, 'trng0');
      for (final target in [
        const HarborFpgaTarget.cyclone4e(),
        const HarborSimTarget(),
      ]) {
        expect(device.check(t, _ctx(target: target)), hasLength(1));
      }
      for (final text in [
        'ecp5:LFE5U-85F:CABGA381',
        'ecp5:lfe5u-25f:CSFBGA285',
        'ice40:up5k:sg48',
      ]) {
        final target = HarborDeviceTarget.parse(text);
        expect(device.check(t, _ctx(target: target)), isEmpty, reason: text);
      }
      final arty = HarborBoard.get(
        'arty-s7-50',
      ).fpgaTarget(pins: const [], frequency: 50000000);
      expect(device.check(t, _ctx(target: arty)), isEmpty);
      final sky = HarborAsicTarget(
        provider: Sky130Provider(pdkRoot: ''),
        topCell: 'top',
      );
      expect(device.check(t, _ctx(target: sky)), isEmpty);
      expect(HarborTrngDevice(testNoise: true).check(t, _ctx()), isEmpty);
      for (final text in ['trng:0x7000:0x20', 'trng:0x7008']) {
        final bad = _spec(set, text);
        expect(device.check(bad, _ctx(target: arty)), hasLength(1));
      }
      expect(device.interrupts(t), 0);
    });

    test('trng interval has limits', () {
      final issues = <HarborDeviceIssue>[];
      for (final v in [4, 2048]) {
        set.parseAll(['trng:0x7000:interval=$v'], _ctx(), issues);
      }
      expect(issues, hasLength(2));
    });

    test('unit-id needs a Xilinx 7-series target', () {
      final u = _spec(set, 'unit-id:0x1000');
      final device = _device(set, 'unit-id');
      expect(device.check(u, _ctx()).single.device, 'unit_id0');
      final ecp5 = HarborDeviceTarget.parse(
        'ecp5:LFE5U-85F:CABGA381',
        frequency: 50000000,
      );
      expect(device.check(u, _ctx(target: ecp5)), hasLength(1));
      expect(
        device.check(u, _ctx(target: const HarborSimTarget())),
        hasLength(1),
      );
      final arty = HarborBoard.get(
        'arty-s7-50',
      ).fpgaTarget(pins: const [], frequency: 50000000);
      expect(device.check(u, _ctx(target: arty)), isEmpty);
    });
  });

  test('a tilelink fabric builds the simple devices', () {
    final ctx = _ctx(fabric: HarborFabricKind.tilelink);
    for (final text in [
      'sram:0x80000000:4K',
      'uart:0x1000',
      'clint:0x2000000',
      'plic:0xc000000',
      'gpio:0x3000',
      'watchdog:0x4000',
    ]) {
      final s = _spec(set, text);
      final parts = _device(set, s.type).build(s, ctx);
      expect(parts.peripheral, isNotNull, reason: text);
    }
  });

  for (final kind in [HarborFabricKind.wishbone, HarborFabricKind.axi4]) {
    group('build on ${kind.name}', () {
      final ctx = _ctx(fabric: kind);
      final bus = _busPrefix[kind]!;

      HarborDeviceParts build(String text, [HarborDeviceContext? c]) {
        final s = _spec(set, text);
        return _device(set, s.type).build(s, c ?? ctx);
      }

      test('sram', () {
        final p = build('sram:0x80000000:4K');
        expect(p.peripheral, isA<HarborSram>());
        expect(_ports(p), contains(bus));
        expect(p.pins, isEmpty);
      });

      test('uart', () {
        final p = build('uart:0x10000000');
        final uart = p.peripheral! as HarborUart;
        expect(uart.regShift, kind == HarborFabricKind.axi4 ? 2 : 0);
        expect(_ports(p), contains(bus));
        expect(
          {for (final pin in p.pins) pin.port: pin.pad},
          {'tx': 'uart0_tx', 'rx': 'uart0_rx'},
        );
      });

      test('uart clock', () {
        final c = _ctx(fabric: kind, clocks: {'uart': 24000000});
        final s = _spec(set, 'uart:0x10000000:clock=uart', c);
        final p = _device(set, 'uart').build(s, c);
        expect((p.peripheral! as HarborUart).clockFrequency, 24000000);
        expect(p.clockDomain, 'uart');
      });

      test('clint', () {
        final p = build('clint:0x2000000');
        expect(p.peripheral, isA<HarborClint>());
        expect(_ports(p), contains(bus));
      });

      test('plic', () {
        final p = build('plic:0xc000000:sources=5');
        final plic = p.peripheral! as HarborPlic;
        expect(plic.sources, 5);
        expect(_ports(p), contains(bus));
      });

      test('plic with one source', () {
        final p = build('plic:0xc000000:sources=1');
        expect((p.peripheral! as HarborPlic).sources, 1);
      });

      test('gpio', () {
        final p = build('gpio:0x3000:pins=16');
        final gpio = p.peripheral! as HarborGpio;
        expect(gpio.pinCount, 16);
        expect(_ports(p), contains(bus));
        expect(p.pins.map((x) => x.port), ['gpio_in', 'gpio_out', 'gpio_dir']);
      });

      test('watchdog', () {
        final p = build('watchdog:0x5000');
        expect(p.peripheral, isA<HarborWatchdog>());
        expect(_ports(p), contains(bus));
      });

      test('unit-id', () {
        final arty = HarborBoard.get(
          'arty-s7-50',
        ).fpgaTarget(pins: const [], frequency: 50000000);
        final p = build('unit-id:0x6000', _ctx(fabric: kind, target: arty));
        expect(p.peripheral, isA<HarborUnitId>());
        expect(_ports(p), contains(bus));
      });

      test('unit-id with no source throws', () {
        expect(() => build('unit-id:0x6000'), throwsStateError);
      });

      test('trng', () {
        final arty = HarborBoard.get(
          'arty-s7-50',
        ).fpgaTarget(pins: const [], frequency: 50000000);
        final p = build(
          'trng:0x7000:interval=64',
          _ctx(fabric: kind, target: arty),
        );
        final trng = p.peripheral! as HarborTrng;
        expect(trng.interval, 64);
        expect(trng.testNoise, isFalse);
        expect(_ports(p), contains(bus));
        expect(_ports(p), isNot(contains('noise')));
        expect(p.pins, isEmpty);
      });

      test('trng builds on ecp5 and ice40', () async {
        for (final (text, lengths) in [
          ('ecp5:lfe5u-25f:CSFBGA285', [5, 7, 9, 11]),
          ('ice40:up5k:sg48', [3, 5, 7, 9]),
        ]) {
          final target = HarborDeviceTarget.parse(text);
          final s = _spec(set, 'trng=trng:0x10006000');
          final c = _ctx(fabric: kind, target: target);
          expect(_device(set, 'trng').check(s, c), isEmpty);
          final trng = build('trng=trng:0x10006000', c).peripheral!;
          await trng.build();
          expect(
            trng.subModules.whereType<HarborNoiseRing>().map((r) => r.cells),
            lengths,
          );
        }
      });

      test('trng with test noise has a noise pin', () {
        final s = _spec(set, 'trng:0x7000');
        final p = HarborTrngDevice(testNoise: true).build(s, ctx);
        expect((p.peripheral! as HarborTrng).testNoise, isTrue);
        expect(
          {for (final pin in p.pins) pin.port: pin.pad},
          {'noise': 'trng0_noise'},
        );
      });

      test('soc facts reach the peripherals', () {
        final c = HarborDeviceContext.fromValues(
          fabricHz: 50000000,
          fabric: kind,
          hartCount: 3,
          interruptContexts: 6,
          memoryIdWidth: 4,
        );
        expect(c.deviceFor('uart'), isNull);
        final clint = build('clint:0x2000000', c).peripheral! as HarborClint;
        expect(clint.hartCount, 3);
        final plic = build('plic:0xc000000', c).peripheral! as HarborPlic;
        expect(plic.contexts, 6);
        final sram = build('sram:0x80000000:4K', c).peripheral! as HarborSram;
        expect(sram.idWidth, 4);
      });

      test('reset adds the controller to the SoC', () {
        final s = _spec(set, 'reset:0x4000');
        final p = _device(set, 'reset').build(s, ctx);
        expect(p.peripheral, isNull);
        final soc = HarborSoC(
          name: 't',
          compatible: 't',
          fabricKind: kind,
          softReset: true,
        );
        p.extra!(soc);
        final reset = soc.peripherals.single;
        expect(reset, isA<HarborResetController>());
        expect(reset.inputs.keys, contains(bus));
      });

      test('apply adds the reset controller last', () {
        final specs = [
          _spec(set, 'reset:0x4000'),
          _spec(set, 'watchdog:0x5000'),
          _spec(set, 'uart:0x10000000'),
        ];
        final soc = HarborSoC(
          name: 't',
          compatible: 't',
          fabricKind: kind,
          softReset: true,
        );
        set.apply(soc, specs, _ctx(fabric: kind));
        expect(soc.peripherals.map((m) => m.runtimeType), [
          HarborWatchdog,
          HarborUart,
          HarborResetController,
        ]);
      });

      test('apply with a reset and no watchdog', () {
        final specs = [_spec(set, 'reset:0x4000')];
        final soc = HarborSoC(
          name: 't',
          compatible: 't',
          fabricKind: kind,
          softReset: true,
        );
        set.apply(soc, specs, _ctx(fabric: kind));
        expect(soc.peripherals.single, isA<HarborResetController>());
      });
    });
  }
}
