// The PCIe host bridge on a SoC in simulation: the MSI forward and a wired
// interrupt into the IMSIC, the status page and an outbound read.

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../util/pcie_dma_bench.dart';
import '../util/pcie_host_model.dart';
import '../util/pcie_host_bridge_soc_rig.dart';

void main() {
  tearDown(() async => Simulator.reset());

  group('on the fabric', () {
    test(
      'a host MSI forward and a wired interrupt raise seip of one hart',
      () async {
        final b = await HostBridgeSocBench.create(uart: true);
        await b.enable(5);
        await b.cpu.write(hbSramBase + 0x40, 0x1111111111111111);
        expect(b.seip, isFalse);
        await b.forward(hbImsicBase, 5);
        await b.waitUntil(() => b.seip, what: 'seip');
        expect(await b.csr.op(HarborImsicCsrOp.read, 0x80), 1 << 5);
        expect(await b.csr.op(HarborImsicCsrOp.topeiRead, 0), 5 << 16 | 5);
        // An address outside the IMSIC is dropped and counted.
        await b.forward(hbSramBase + 0x40, 6);
        for (var i = 0; i < 40; i++) {
          await b.rig.userClk.nextPosedge;
        }
        expect(await b.status(HarborPcieHostBridge.statusDroppedRange), 1);
        expect(await b.cpu.read(hbSramBase + 0x40), 0x1111111111111111);
        expect(await b.status(HarborPcieHostBridge.statusForwardError), 0);
        expect(b.rig.soc.output('imsic_ignored_msi_count').value.toInt(), 0);
        // A forward to a machine file is dropped and counted. A CPU write to
        // the same address sets the bit, so only the forward range stops it.
        await b.forward(hbImsicMBase, 3);
        for (var i = 0; i < 40; i++) {
          await b.rig.userClk.nextPosedge;
        }
        expect(await b.status(HarborPcieHostBridge.statusDroppedRange), 2);
        expect(await b.csr.op(HarborImsicCsrOp.read, 0x80, 0, true), 0);
        await b.cpu.write(hbImsicMBase, 3, sel: 0x0f);
        expect(await b.csr.op(HarborImsicCsrOp.read, 0x80, 0, true), 1 << 3);
        // A claim clears the pending bit and seip falls.
        expect(await b.csr.op(HarborImsicCsrOp.topeiClaim, 0), 5 << 16 | 5);
        await b.waitUntil(() => !b.seip, what: 'seip low');

        // The UART interrupt goes through the S domain of the APLIC as an MSI
        // to identity 9 of the same hart.
        final uart = b.rig.uart!;
        final n = b.routing.sourceIndexOf(uart.name)!;
        const sDomain = hbAplicBase + 0x4000;
        await b.csr.op(HarborImsicCsrOp.set, 0xc0, 1 << 9);
        await b.write32(sDomain, 0x100);
        await b.write32(sDomain + 4 * n, 6);
        await b.write32(sDomain + 0x3000 + 4 * n, 9);
        await b.write32(sDomain + 0x1EDC, n);
        expect(b.seip, isFalse);
        final aplicIn = b.rig.controller.input('src_irq_$n');
        await b.write32(hbUartBase + 4, 2);
        var cycles = 0;
        while (aplicIn.value.toInt() != 1) {
          await b.rig.sysClk.nextPosedge;
        }
        while (!b.seip) {
          await b.rig.sysClk.nextPosedge;
          cycles++;
          expect(cycles, lessThanOrEqualTo(17), reason: 'seip from the APLIC');
        }
        expect(await b.csr.op(HarborImsicCsrOp.read, 0x80), 1 << 9);
        expect(b.rig.soc.output('aplic_msi_error_count').value.toInt(), 0);
        await b.write32(hbUartBase + 4, 0);
        expect(await b.csr.op(HarborImsicCsrOp.topeiClaim, 0), 9 << 16 | 9);
        await b.waitUntil(() => !b.seip, what: 'seip low after the claim');
        await b.finish();
      },
      timeout: const Timeout(Duration(minutes: 5)),
    );

    test(
      'the status page reads the host state and the forward counts',
      () async {
        final b = await HostBridgeSocBench.create();
        // The page has 32 bit registers on a 64 bit fabric.
        Future<int> status(int offset) async {
          final upper = offset & 4 != 0;
          final v = await b.cpu.read(
            hbStatusBase + offset,
            sel: upper ? 0xf0 : 0x0f,
          );
          return (upper ? v >>> 32 : v) & 0xffffffff;
        }

        expect(await status(HarborPcieHostBridge.statusHost), 0);
        expect(await status(HarborPcieHostBridge.statusDroppedFull), 0);
        // An address above the fabric width is dropped and counted.
        await b.bar4Write(HarborPcieHostBridge.registerMsiAddrLow, hbSramBase);
        await b.bar4Write(HarborPcieHostBridge.registerMsiAddrHigh, 1);
        await b.bar4Write(HarborPcieHostBridge.registerMsiData, 5);
        for (var i = 0; i < 40; i++) {
          await b.rig.userClk.nextPosedge;
        }
        expect(await status(HarborPcieHostBridge.statusDroppedRange), 1);
        await b.bar4Write(HarborPcieHostBridge.registerMboxRingLow, 0x50000000);
        await b.bar4Write(HarborPcieHostBridge.registerMboxRingSize, 8);
        await b.bar4Write(HarborPcieHostBridge.registerMboxCtrl, 1);
        for (var i = 0; i < 40; i++) {
          await b.rig.userClk.nextPosedge;
        }
        expect(await status(HarborPcieHostBridge.statusHost), 1);
        await b.finish();
      },
      timeout: const Timeout(Duration(minutes: 5)),
    );

    test(
      'an outbound MEM read reaches the PCIe TX',
      () async {
        final b = await HostBridgeSocBench.create();
        const hostBase = 0x20000000;
        const word = 0x1122334455667788;
        b.host.memory.write(hostBase + 0x100, leBytes(word, 8));
        await b.mapMemWindow();

        final got = await b.cpu.read(hbMemBase + 0x100);
        expect(got, word);
        final reads = [
          for (final t in b.sent)
            if (t.kind == PcieTlpKind.memRead32 ||
                t.kind == PcieTlpKind.memRead64)
              t,
        ];
        expect(reads, hasLength(1));
        expect(reads.single.address, hostBase + 0x100);
        expect(reads.single.tag, inInclusiveRange(28, 31));
        await b.finish();
      },
      timeout: const Timeout(Duration(minutes: 5)),
    );
  });

  group('the status words', () {
    test('words 9 and 10 stay the crossing words and 11 and 12 are the forward '
        'words', () async {
      final b = await HostBridgeSocBench.create();
      Future<int> word(int i) async =>
          (await b.cpu.read(hbPcieStatusBase + 0x10 + 8 * i, sel: 0x0f)) &
          0xffffffff;
      expect(await word(9), 0);
      expect(await word(10), 0);
      expect(await word(11), 0);
      // An address above the fabric width counts as dropped.
      await b.bar4Write(HarborPcieHostBridge.registerMsiAddrHigh, 1);
      await b.bar4Write(HarborPcieHostBridge.registerMsiData, 40);
      for (var i = 0; i < 40; i++) {
        await b.rig.userClk.nextPosedge;
      }
      expect(await word(11) & 0xffff, 1, reason: 'dropped forward count');
      expect(await word(12), 0, reason: 'nothing held, wedged or stalled');
      expect(await word(9), 0, reason: 'the DMA crossing drops nothing');
      expect(await word(10), 0, reason: 'the BAR2 crossing drops nothing');
      await b.finish();
    }, timeout: const Timeout(Duration(minutes: 5)));
  });
}
