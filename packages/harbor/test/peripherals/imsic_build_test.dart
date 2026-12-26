import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

const _sm = HarborImsicLevels.supervisorAndMachine;

int _flopBits(Module m) =>
    m.subModules
        .whereType<Sequential>()
        .expand((s) => s.outputs.values)
        .fold(0, (n, o) => n + o.width) +
    m.subModules
        .where((s) => s is! Sequential)
        .fold(0, (n, s) => n + _flopBits(s));

void main() {
  group('build checks', () {
    HarborImsic make({
      int harts = 2,
      HarborImsicLevels levels = HarborImsicLevels.supervisor,
      int identities = 63,
      int xlen = 64,
      int? hartIndexBits,
      int groupIndexBits = 0,
      int groupIndexShift = 24,
      int guestIndexBits = 0,
      int sBase = 0x28000000,
      int? mBase,
      int fabricAddressWidth = 32,
    }) => HarborImsic(
      harts: harts,
      levels: levels,
      identities: identities,
      xlen: xlen,
      hartIndexBits: hartIndexBits,
      groupIndexBits: groupIndexBits,
      groupIndexShift: groupIndexShift,
      guestIndexBits: guestIndexBits,
      sBase: sBase,
      mBase: mBase,
      fabricAddressWidth: fabricAddressWidth,
    );

    test('ranges', () {
      expect(() => make(harts: 0), throwsRangeError);
      for (final n in [0, 62, 64, 100, 2048, 2111]) {
        expect(() => make(identities: n), throwsRangeError, reason: '$n');
      }
      expect(() => make(guestIndexBits: 8), throwsRangeError);
      expect(() => make(hartIndexBits: 16), throwsRangeError);
      expect(() => make(groupIndexBits: 8), throwsRangeError);
      expect(() => make(groupIndexShift: 56), throwsRangeError);
      expect(() => make(harts: 3, hartIndexBits: 1), throwsRangeError);
      expect(
        () => make(harts: 3, hartIndexBits: 1, groupIndexBits: 1),
        returnsNormally,
      );
      expect(
        () => make(
          hartIndexBits: 4,
          guestIndexBits: 3,
          groupIndexBits: 1,
          groupIndexShift: 18,
        ),
        throwsRangeError,
      );
      // The window must fit in the fabric address.
      expect(() => make(fabricAddressWidth: 29), throwsRangeError);
      expect(() => make(fabricAddressWidth: 30), returnsNormally);
      expect(() => make(sBase: 0xFFFFE000), returnsNormally);
      expect(() => make(levels: _sm, mBase: 0x1FFFFE000), throwsRangeError);
      expect(() => make(fabricAddressWidth: 0), throwsRangeError);
    });

    test('arguments', () {
      expect(() => make(xlen: 128), throwsArgumentError);
      expect(() => make(levels: _sm), throwsArgumentError);
      expect(() => make(mBase: 0x24000000), throwsArgumentError);
      expect(() => make(sBase: 0x28001000), throwsArgumentError);
      expect(() => make(levels: _sm, mBase: 0x24001000), throwsArgumentError);
      expect(
        () => make(levels: _sm, mBase: 0x28000000, sBase: 0x28000000),
        throwsArgumentError,
      );
      // Only the window of 2 pages must align.
      expect(() => make(sBase: 0x28002000), returnsNormally);
    });

    test('regions', () {
      final i = make(
        harts: 3,
        guestIndexBits: 1,
        levels: _sm,
        mBase: 0x24000000,
      );
      expect(i.sRange.start, 0x28000000);
      expect(i.sRange.size, 4 << 13);
      expect(i.mRange!.size, 4 << 12);
      expect(i.secondarySlaves.single.busInterfaceName, 'mbus');
      expect(make().mRange, isNull);
      expect(make().secondarySlaves, isEmpty);
      final g = make(harts: 3, hartIndexBits: 1, groupIndexBits: 1);
      expect(g.sRange.size, 2 << 24);
      // The SoC maps the full span of both groups.
      expect((g.busRange.start, g.busRange.size), (0x28000000, 2 << 24));
    });
  });

  group('device tree', () {
    String dts(HarborImsic imsic) => HarborDeviceTreeGenerator(
      model: 'm',
      compatible: 'c',
      cpus: [
        for (var h = 0; h < imsic.harts; h++)
          HarborCpu(hartId: h, isa: 'rv64imac'),
      ],
      peripherals: [imsic],
    ).generate();

    test('supervisor and machine nodes', () {
      final text = dts(
        HarborImsic(
          harts: 2,
          levels: _sm,
          sBase: 0x28000000,
          mBase: 0x24000000,
        ),
      );
      expect(
        text,
        contains(
          '        imsic_s: interrupt-controller@28000000 {\n'
          '            compatible = "harbor,imsics", "riscv,imsics";\n'
          '            reg = <0x28000000 0x2000>;\n'
          '            interrupts-extended = <&cpu0_intc 0x9 &cpu1_intc 0x9>;\n'
          '            interrupt-controller;\n'
          '            #interrupt-cells = <0>;\n'
          '            msi-controller;\n'
          '            #msi-cells = <0>;\n'
          '            riscv,num-ids = <63>;\n'
          '        };',
        ),
      );
      expect(
        text,
        contains(
          '        imsic_m: interrupt-controller@24000000 {\n'
          '            compatible = "harbor,imsics", "riscv,imsics";\n'
          '            reg = <0x24000000 0x2000>;\n'
          '            interrupts-extended = <&cpu0_intc 0xb &cpu1_intc 0xb>;\n',
        ),
      );
      expect(text, contains('cpu1_intc: interrupt-controller {'));
      expect(text, isNot(contains('interrupt-parent')));
    });

    test('index bits that differ from the defaults', () {
      final text = dts(
        HarborImsic(
          harts: 3,
          sBase: 0x28000000,
          identities: 255,
          hartIndexBits: 1,
          groupIndexBits: 1,
          groupIndexShift: 20,
          guestIndexBits: 2,
        ),
      );
      expect(text, contains('reg = <0x28000000 0x8000 0x28100000 0x4000>;'));
      expect(text, contains('riscv,num-ids = <255>;'));
      expect(text, contains('riscv,guest-index-bits = <2>;'));
      expect(text, contains('riscv,hart-index-bits = <1>;'));
      expect(text, contains('riscv,group-index-bits = <1>;'));
      expect(text, contains('riscv,group-index-shift = <20>;'));
    });

    test('a hart with no cpu node is an error', () {
      final gen = HarborDeviceTreeGenerator(
        model: 'm',
        compatible: 'c',
        cpus: [HarborCpu(hartId: 0, isa: 'rv64imac')],
        peripherals: [HarborImsic(harts: 2, sBase: 0x28000000)],
      );
      expect(gen.generate, throwsArgumentError);
    });

    test('default index bits are left out', () {
      final text = dts(HarborImsic(harts: 4, sBase: 0x28000000));
      expect(text, isNot(contains('riscv,hart-index-bits')));
      expect(text, isNot(contains('riscv,group-index')));
      expect(text, isNot(contains('riscv,guest-index-bits')));
    });
  });

  group('flops', () {
    for (final (ids, total, rest) in [(63, 1196, 656), (255, 2744, 660)]) {
      test('harts 2, S and M, $ids identities', () async {
        final imsic = HarborImsic(
          harts: 2,
          levels: _sm,
          identities: ids,
          sBase: 0x28000000,
          mBase: 0x24000000,
        );
        await imsic.build();
        // eip and eie, eidelivery and eithreshold of 4 files.
        final files = 4 * (2 * (ids + 1) + 1 + ids.bitLength);
        final bits = _flopBits(imsic);
        printOnFailure('flop bits $bits, file state $files');
        expect(bits, total);
        // The two crossed CSR ports, the lines and the counters. The claimed
        // identity of each port grows with the identity width.
        expect(bits - files, rest);
      });
    }
  });
}
