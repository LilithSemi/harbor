import 'package:harbor/harbor.dart';
import 'package:harbor/src/peripherals/sram_core.dart';
import 'package:test/test.dart';

/// A memory must be the size it was asked for, or say so.
void main() {
  test('a generic memory builds at full size', () async {
    final sram = HarborSram(baseAddress: 0, size: 64 * 1024);
    await sram.build();
    final core = sram.subModules.whereType<HarborSramCore>().single;
    expect(core.words, equals(16384), reason: '64KiB of 32-bit words');
    expect(core.subModules.whereType<HarborSramModel>(), hasLength(1));
  });

  test('a Verilator target gets a behavioral array at full size', () async {
    const target = HarborSimTarget(topCell: 'soc', frequency: 25000000);
    final sram = HarborSram(
      baseAddress: 0,
      size: 64 * 1024,
      busAddressWidth: 32,
      target: target,
    );
    await sram.build();

    final core = sram.subModules.whereType<HarborSramCore>().single;
    final array = core.subModules.whereType<HarborSramSimArray>().single;
    expect(array.words, equals(16384), reason: '64KiB of 32-bit words');
    final rtl = array.simRtl;
    expect(rtl, contains('module ${array.definitionName} ('));
    expect(rtl, contains('mem [0:16383]'));
    expect(rtl, contains('if (read) rdData <= mem[addr];'));
    expect(rtl, contains('if (wrMask[b])'), reason: 'per-lane write enables');
  });

  test('two different memories get different definition names', () {
    // One emitted file per definition: a collision would clobber a body.
    final small = HarborSramSimArray(words: 1024, dataWidth: 32);
    final big = HarborSramSimArray(words: 16384, dataWidth: 32);
    expect(small.definitionName, isNot(equals(big.definitionName)));
  });
}
