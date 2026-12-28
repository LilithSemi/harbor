import 'package:harbor/harbor.dart';
import 'package:test/test.dart';

HarborFpgaTarget _fpga(HarborDeviceTarget t) => t as HarborFpgaTarget;

void main() {
  group('HarborDeviceTarget.parse', () {
    test('ecp5', () {
      final t = _fpga(HarborDeviceTarget.parse('ecp5:lfe5u-85f:CABGA381'));
      expect(t.vendor, HarborFpgaVendor.ecp5);
      expect(t.device, 'lfe5u-85f');
      expect(t.package, 'CABGA381');
      expect(t.speedGrade, '6');
    });

    test('ecp5 speed', () {
      final t = _fpga(
        HarborDeviceTarget.parse('ecp5:lfe5u-85f:CABGA381:speed=8'),
      );
      expect(t.speedGrade, '8');
      expect(
        () => HarborDeviceTarget.parse('ecp5:lfe5u-85f:CABGA381:speed=5'),
        throwsArgumentError,
      );
    });

    test('ice40', () {
      final t = _fpga(HarborDeviceTarget.parse('ice40:up5k:sg48'));
      expect(t.vendor, HarborFpgaVendor.ice40);
      expect(t.package, 'sg48');
    });

    test('spartan7 keyword picks the family from the part', () {
      final s = _fpga(HarborDeviceTarget.parse('spartan7:xc7s50:csga324'));
      expect(s.vendor, HarborFpgaVendor.openXc7);
      expect(s.name, 'spartan7-xc7s50');
      expect(s.useHimbaechel, isTrue);
      final a = _fpga(HarborDeviceTarget.parse('spartan7:xc7a200t:fbg484'));
      expect(a.name, 'artix7-xc7a200t');
      final k = _fpga(HarborDeviceTarget.parse('spartan7:xc7k325t:ffg900'));
      expect(k.name, 'kintex7-xc7k325t');
    });

    test('artix7 and kintex7 keywords', () {
      expect(
        _fpga(HarborDeviceTarget.parse('artix7:xc7a35t:cpg236')).name,
        'artix7-xc7a35t',
      );
      expect(
        _fpga(HarborDeviceTarget.parse('kintex7:xc7k325t:ffg900')).name,
        'kintex7-xc7k325t',
      );
      expect(
        () => HarborDeviceTarget.parse('artix7:xc7s50:csga324'),
        throwsArgumentError,
      );
    });

    test('spartan7 options', () {
      final c = _fpga(
        HarborDeviceTarget.parse('spartan7:xc7s50:csga324:lut6cost=3'),
      );
      expect(c.xilinxLut6Cost, 3);
      final s = _fpga(
        HarborDeviceTarget.parse('spartan7:xc7s50:csga324:speed=2'),
      );
      expect(s.speedGrade, '2');
      expect(
        () => HarborDeviceTarget.parse('spartan7:xc7s50:csga324:speed=4'),
        throwsArgumentError,
      );
      expect(
        () => HarborDeviceTarget.parse('spartan7:xc7s50:csga324:lut6cost=0'),
        throwsArgumentError,
      );
      expect(
        () => HarborDeviceTarget.parse('spartan7:xc7a35t:cpg236:lut6cost=3'),
        throwsArgumentError,
      );
    });

    test('verilator and sim', () {
      final plain = HarborDeviceTarget.parse('verilator') as HarborSimTarget;
      expect(plain.trace, isFalse);
      expect(plain.threads, 1);
      final alias = HarborDeviceTarget.parse('sim') as HarborSimTarget;
      expect(alias.trace, isFalse);
      final full =
          HarborDeviceTarget.parse('verilator:trace:threads=4')
              as HarborSimTarget;
      expect(full.trace, isTrue);
      expect(full.threads, 4);
      final order =
          HarborDeviceTarget.parse('verilator:threads=2:trace')
              as HarborSimTarget;
      expect(order.trace, isTrue);
      expect(order.threads, 2);
    });

    test('nofsm option', () {
      expect(
        _fpga(HarborDeviceTarget.parse('spartan7:xc7s50:csga324:nofsm')).noFsm,
        isTrue,
      );
      final both = _fpga(
        HarborDeviceTarget.parse('spartan7:xc7s50:csga324:lut6cost=3:nofsm'),
      );
      expect(both.noFsm, isTrue);
      expect(both.xilinxLut6Cost, 3);
      expect(
        _fpga(HarborDeviceTarget.parse('kintex7:xc7k325t:ffg900:nofsm')).noFsm,
        isTrue,
      );
      expect(
        _fpga(HarborDeviceTarget.parse('artix7:xc7a35t:cpg236')).noFsm,
        isFalse,
      );
      final ecp5 = _fpga(
        HarborDeviceTarget.parse('ecp5:lfe5u-85f:CABGA381:nofsm:speed=7'),
      );
      expect(ecp5.noFsm, isTrue);
      expect(ecp5.speedGrade, '7');
      expect(
        _fpga(
          HarborDeviceTarget.parse('ecp5:lfe5u-85f:CABGA381:speed=8:nofsm'),
        ).noFsm,
        isTrue,
      );
      expect(
        _fpga(HarborDeviceTarget.parse('ecp5:lfe5u-85f:CABGA381')).noFsm,
        isFalse,
      );
      expect(
        () => HarborDeviceTarget.parse('ecp5:lfe5u-85f:CABGA381:nofsm:nofsm'),
        throwsArgumentError,
      );
      expect(
        () => HarborDeviceTarget.parse('ice40:up5k:sg48:nofsm'),
        throwsArgumentError,
      );
      expect(
        () => HarborDeviceTarget.parse('spartan7:xc7s50:csga324:nofsm:nofsm'),
        throwsArgumentError,
      );
    });

    test('artix7 and kintex7 take speed, lut6cost is Spartan-7 only', () {
      expect(
        _fpga(
          HarborDeviceTarget.parse('artix7:xc7a35t:cpg236:speed=2'),
        ).speedGrade,
        '2',
      );
      expect(
        _fpga(
          HarborDeviceTarget.parse('kintex7:xc7k325t:ffg900:speed=3'),
        ).speedGrade,
        '3',
      );
      expect(
        () => HarborDeviceTarget.parse('kintex7:xc7k325t:ffg900:lut6cost=3'),
        throwsArgumentError,
      );
      expect(
        () => HarborDeviceTarget.parse('ecp5:lfe5u-85f:CABGA381:lut6cost=3'),
        throwsArgumentError,
      );
    });

    test('sim:trace', () {
      final t = HarborDeviceTarget.parse('sim:trace') as HarborSimTarget;
      expect(t.trace, isTrue);
    });

    test('bad text names the accepted forms', () {
      for (final bad in [
        '',
        'ecp5',
        'ecp5:lfe5u-85f',
        'ecp5:a:b:c:d',
        'ice40:up5k:sg48:speed=1',
        'verilator:fast',
        'verilator:threads=0',
        'verilator:threads=x',
        'verilator:trace:trace',
        'spartan7:xc9:pkg',
        'cyclone4:ep4ce40:f23',
        'sky130:hd',
        'gf180mcu',
      ]) {
        expect(
          () => HarborDeviceTarget.parse(bad),
          throwsA(
            isA<ArgumentError>().having(
              (e) => e.toString(),
              'message',
              contains('verilator'),
            ),
          ),
          reason: bad,
        );
      }
    });
  });

  group('HarborDeviceContext.fromStrings', () {
    test('board only gives the board target and oscillator', () {
      final board = HarborBoard.get('ulx3s-85f');
      final ctx = HarborDeviceContext.fromStrings(
        board: 'ulx3s-85f',
        fabricHz: 50000000,
      );
      expect(ctx.board?.name, board.name);
      final t = _fpga(ctx.target!);
      expect(t.device, board.device);
      expect(t.package, board.package);
      expect(ctx.oscillatorHz, board.oscillatorHz);
      expect(ctx.clockHz(null), 50000000);
    });

    test('target alone gives no board and fabric oscillator', () {
      final ctx = HarborDeviceContext.fromStrings(
        target: 'ice40:up5k:sg48',
        fabricHz: 12000000,
      );
      expect(ctx.board, isNull);
      expect(ctx.oscillatorHz, 12000000);
    });

    test('board speed grade and toolchain are not compared', () {
      final ctx = HarborDeviceContext.fromStrings(
        board: 'ulx3s-85f:7',
        target: 'ecp5:lfe5u-85f:CABGA381',
        fabricHz: 50000000,
      );
      expect(ctx.board!.speedGrade, '7');
      expect(ctx.target, isNotNull);
    });

    test('a target that is not the board part throws', () {
      for (final target in [
        'ecp5:lfe5u-45f:CABGA381',
        'ecp5:lfe5u-85f:CABGA256',
        'ice40:up5k:sg48',
        'spartan7:xc7s50:csga324',
      ]) {
        expect(
          () => HarborDeviceContext.fromStrings(
            board: 'ulx3s-85f',
            target: target,
            fabricHz: 50000000,
          ),
          throwsArgumentError,
          reason: target,
        );
      }
    });

    test('a vivado board takes an openXC7 target string', () {
      final ctx = HarborDeviceContext.fromStrings(
        board: 'kc705:toolchain=vivado',
        target: 'kintex7:xc7k325t:ffg900',
        fabricHz: 50000000,
      );
      expect(ctx.board!.vendor, HarborFpgaVendor.vivado);
      expect(_fpga(ctx.target!).vendor, HarborFpgaVendor.openXc7);
    });

    test('board and target string give the same frequency', () {
      final byBoard = HarborDeviceContext.fromStrings(
        board: 'ulx3s-85f',
        fabricHz: 50000000,
      );
      final byText = HarborDeviceContext.fromStrings(
        target: 'ecp5:lfe5u-85f:CABGA381',
        fabricHz: 50000000,
      );
      expect(_fpga(byBoard.target!).frequency, 50000000);
      expect(_fpga(byText.target!).frequency, 50000000);
    });

    test('a very long digit string is an ArgumentError', () {
      expect(
        () => HarborDeviceContext.fromStrings(
          fabricHz: 50000000,
          clocks: ['x=${'9' * 40}'],
        ),
        throwsArgumentError,
      );
    });

    test('a simulation target goes with a board', () {
      final ctx = HarborDeviceContext.fromStrings(
        board: 'ulx3s-85f',
        target: 'verilator',
        fabricHz: 50000000,
      );
      expect(ctx.target, isA<HarborSimTarget>());
    });

    test('oscillator that differs from the board throws', () {
      expect(
        () => HarborDeviceContext.fromStrings(
          board: 'ulx3s-85f',
          fabricHz: 50000000,
          oscillator: '100M',
        ),
        throwsArgumentError,
      );
    });

    test('oscillator string sets the value without a board', () {
      final ctx = HarborDeviceContext.fromStrings(
        fabricHz: 50000000,
        oscillator: '12M',
      );
      expect(ctx.oscillatorHz, 12000000);
    });

    test('clocks parse with K, M and G suffixes', () {
      final ctx = HarborDeviceContext.fromStrings(
        fabricHz: 50000000,
        clocks: ['usb=48M', 'slow=32768', 'k=10K', 'fast_2=1G'],
      );
      expect(ctx.clockHz('usb'), 48000000);
      expect(ctx.clockHz('slow'), 32768);
      expect(ctx.clockHz('k'), 10000);
      expect(ctx.clockHz('fast_2'), 1000000000);
      expect(() => ctx.clockHz('nope'), throwsArgumentError);
    });

    test('bad clock names the key', () {
      expect(
        () => HarborDeviceContext.fromStrings(
          fabricHz: 50000000,
          clocks: ['x=abc'],
        ),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.toString(),
            'message',
            contains('x'),
          ),
        ),
      );
    });

    test('bad clock entries throw', () {
      for (final bad in [
        'x',
        'x=',
        '=5',
        'x=0',
        'x=0M',
        'x=-5',
        'x=+5',
        'x= 5',
        'x=5 ',
        'x=5m',
        'x=1.5M',
        'X=5',
        '1x=5',
        'a-b=5',
      ]) {
        expect(
          () => HarborDeviceContext.fromStrings(
            fabricHz: 50000000,
            clocks: [bad],
          ),
          throwsArgumentError,
          reason: bad,
        );
      }
    });

    test('duplicate clock name throws', () {
      expect(
        () => HarborDeviceContext.fromStrings(
          fabricHz: 50000000,
          clocks: ['usb=48M', 'usb=48M'],
        ),
        throwsArgumentError,
      );
    });

    test('bus facts pass through', () {
      final ctx = HarborDeviceContext.fromStrings(
        fabricHz: 50000000,
        fabric: HarborFabricKind.axi4,
        busAddressWidth: 40,
        busDataWidth: 64,
      );
      expect(ctx.fabric, HarborFabricKind.axi4);
      expect(ctx.busAddressWidth, 40);
      expect(ctx.busDataWidth, 64);
    });

    test('dma facts have defaults and pass through', () {
      final wb = HarborDeviceContext.fromStrings(fabricHz: 50000000);
      expect(wb.dmaOutstanding, 1);
      expect(wb.dmaBurstBeats, 16);
      expect(wb.dmaTargetRanges, isNull);
      final axi = HarborDeviceContext.fromStrings(
        fabricHz: 50000000,
        fabric: HarborFabricKind.axi4,
      );
      expect(axi.dmaOutstanding, 4);
      final set = HarborDeviceContext.fromStrings(
        fabricHz: 50000000,
        dmaOutstanding: 2,
        dmaBurstBeats: 1,
        dmaTargetRanges: const [BusAddressRange(0, 16)],
      );
      expect(set.dmaOutstanding, 2);
      expect(set.dmaBurstBeats, 1);
      expect(set.dmaTargetRanges!.single.size, 16);
    });
  });
}
