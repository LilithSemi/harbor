import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../../util/pcie_dma_bench.dart';

void main() {
  tearDown(() async => Simulator.reset());

  test('a tag space of 28 keeps every read tag below 28', () async {
    final b = await DmaBench.create(const DmaConfig(tagSpace: 28), seed: 11);
    b.seedHost(0x80000000, 0x4000);
    b.holdCompletions = true;
    await b.start();
    await b.enable();
    await b.setupRing(dmaCplBase, 4);
    // Each engine reset with reads in flight moves the tag base by 8, so
    // four rounds go past the end of the tag space. The completions of the
    // first three rounds come after their reset and find no read.
    for (var round = 0; round < 4; round++) {
      await b.push(
        hostAddress: 0x80000000,
        localAddress: 0x1000,
        length: 0x1000,
        deviceToHost: false,
      );
      await b.waitUntil(
        () => b.reads.length >= 8 * (round + 1),
        what: 'reads of round $round',
      );
      await b.engineReset();
      await b.cycles(5);
      if (round < 3) {
        b.holdCompletions = false;
        await b.cycles(5000);
        b.holdCompletions = true;
      }
    }
    final tags = b.reads.map((t) => t.tag).toList();
    expect(tags.every((t) => t < 28), isTrue, reason: '$tags');
    expect(tags.skip(24).toSet(), {24, 25, 26, 27, 0, 1, 2, 3});
    // New reads use tags 4 to 11. The held completions of the round before
    // use tags 24 to 3, so they must not land as data.
    await b.push(
      hostAddress: 0x80001000,
      localAddress: 0x3000,
      length: 0x1000,
      deviceToHost: false,
      cookie: 7,
    );
    await b.waitUntil(() => b.reads.length >= 40, what: 'new reads');
    expect(b.reads.skip(32).map((t) => t.tag).toSet(), {
      for (var t = 4; t < 12; t++) t,
    });
    b.holdCompletions = false;
    await b.waitRecordWrites(0, 1);
    expect(b.record(0).cookie, 7);
    expect(b.record(0).code, 0);
    b.checkLocal(0x80001000, 0x3000, 0x1000);
    expect(b.memory.bytes.containsKey(0x1000), isFalse);
    // One count for each stale completion TLP, so there are more than reads.
    expect(
      await b.readReg(HarborPcieDma.registerStaleCompletions),
      greaterThanOrEqualTo(8),
    );
    await b.finish();
  });
}
