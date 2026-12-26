// The PCIe host bridge on a SoC in simulation: a link drop, a forward on a
// shared Wishbone fabric, the mailbox irq and a DMA completion.

import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../util/pcie_dma_bench.dart';
import '../util/pcie_host_model.dart';
import '../util/pcie_host_bridge_soc_rig.dart';

void main() {
  tearDown(() async => Simulator.reset());

  group('the user clock is the fabric clock', () {
    test(
      'a link drop ends a CPU read in flight',
      () async {
        final b = await HostBridgeSocBench.create(sameClock: true);
        await b.mapMemWindow();
        // The host answers no more reads.
        b.running = false;
        final read = b.cpu.access(hbMemBase + 0x100, write: false);
        await b.waitUntil(
          () => b.sent.any(
            (t) =>
                t.kind == PcieTlpKind.memRead32 ||
                t.kind == PcieTlpKind.memRead64,
          ),
          what: 'the read request',
        );
        b.rig.linkUp.inject(0);
        final r = await read;
        expect(r.err, isTrue);
        await b.finish();
      },
      timeout: const Timeout(Duration(minutes: 5)),
    );
  });

  group('a shared Wishbone fabric', () {
    test(
      'a forward behind a stalled ECAM read completes',
      () async {
        final b = await HostBridgeSocBench.create(
          kind: HarborFabricKind.wishbone,
        );
        await b.enable(7);
        const ring = 0x50000000;
        await b.bar4Write(HarborPcieHostBridge.registerMboxRingLow, ring);
        await b.bar4Write(HarborPcieHostBridge.registerMboxRingHigh, 0);
        await b.bar4Write(HarborPcieHostBridge.registerMboxRingSize, 8);
        await b.bar4Write(HarborPcieHostBridge.registerMboxCtrl, 1);
        for (var i = 0; i < 16; i++) {
          await b.rig.userClk.nextPosedge;
        }
        // A config read of device 2 waits for the host answer.
        final read = b.cpu.access(
          hbEcamBase + (2 << 15) + 0x10,
          write: false,
          sel: 0x0f,
        );
        await b.waitUntil(
          () => b.host.memory.read(ring, 4)[3] == 1,
          what: 'the mailbox record',
        );
        final dw0 = b.host.memory.read(ring, 2);
        final seq = dw0[0] | dw0[1] << 8;
        await b.forward(hbImsicBase, 7);
        for (var i = 0; i < 200; i++) {
          await b.rig.userClk.nextPosedge;
        }
        // The stalled read holds the shared bus, so the forward waits.
        expect(b.seip, isFalse);
        expect(hostBridgeOf(b.rig).output('fwd_waiting').value.toInt(), 1);
        await b.bar4Write(HarborPcieHostBridge.registerMboxAnswerLow, 0x5a5a);
        await b.bar4Write(HarborPcieHostBridge.registerMboxAnswerHigh, 0);
        await b.bar4Write(HarborPcieHostBridge.registerMboxAnswer, seq);
        final r = await read;
        expect(r.err, isFalse);
        expect(r.data & 0xffffffff, 0x5a5a);
        await b.waitUntil(() => b.seip, what: 'seip');
        expect(await b.status(HarborPcieHostBridge.statusForwardError), 0);
        expect(await b.status(HarborPcieHostBridge.statusDroppedRange), 0);
        await b.finish();
      },
      timeout: const Timeout(Duration(minutes: 5)),
    );
  });

  group('the paths of the bridge', () {
    test(
      'a mailbox record raises the link irq request',
      () async {
        final b = await HostBridgeSocBench.create();
        await b.bar4Write(HarborPcieHostBridge.registerMboxRingLow, 0x50000000);
        await b.bar4Write(HarborPcieHostBridge.registerMboxRingHigh, 0);
        await b.bar4Write(HarborPcieHostBridge.registerMboxRingSize, 8);
        await b.bar4Write(HarborPcieHostBridge.registerMboxCtrl, 1);
        for (var i = 0; i < 16; i++) {
          await b.rig.userClk.nextPosedge;
        }
        final irq = b.rig.soc.output('irq_request_out');
        expect(irq.value.isValid ? irq.value.toInt() : 0, 0);
        // A config read of device 2 waits for the host answer.
        unawaited(b.cpu.read(hbEcamBase + (2 << 15) + 0x10, sel: 0x0f));
        var seen = 0;
        for (var i = 0; i < 400 && seen == 0; i++) {
          await b.rig.userClk.nextPosedge;
          seen |= irq.value.isValid ? irq.value.toInt() : 0;
        }
        expect(seen, 1, reason: 'one request on vector 0');
        await b.finish();
      },
      timeout: const Timeout(Duration(minutes: 5)),
    );

    test(
      'a DMA completion goes through the router hold to the engine',
      () async {
        final b = await HostBridgeSocBench.create();
        const cplBase = 0x90000000;
        Future<void> reg(int offset, int value) => b.send(
          PcieTlp.memWrite(address: 0xf7000000 + offset, data: leBytes(value)),
          user: HarborPcieStream.userBar0,
        );
        await reg(HarborPcieDma.registerCplBaseLow, cplBase);
        await reg(HarborPcieDma.registerCplBaseHigh, 0);
        await reg(HarborPcieDma.registerCplSize, 4);
        await reg(
          HarborPcieDma.registerIrqMask,
          HarborPcieDma.causeDone | HarborPcieDma.causeError,
        );
        await reg(HarborPcieDma.registerControl, HarborPcieDma.controlEnable);

        final payload = [for (var i = 0; i < 128; i++) (i * 5 + 1) & 0xff];
        b.host.memory.write(0x4000, payload);
        await b.send(
          PcieTlp.memWrite(
            address: 0xf7000000 + HarborPcieDma.registerPush,
            data: [
              for (final v in [
                0x4000,
                0,
                hbSramBase + 0x100,
                0,
                128,
                HarborPcieDma.flagIrq,
                9,
                0,
              ])
                ...leBytes(v),
            ],
          ),
          user: HarborPcieStream.userBar0,
        );
        await b.waitUntil(() {
          final r = DmaRecord(b.host.memory.read(cplBase, 16));
          return r.phase && r.cookie == 9;
        }, what: 'the DMA record');
        expect(DmaRecord(b.host.memory.read(cplBase, 16)).code, 0);
        final reads = [
          for (final t in b.sent)
            if (t.kind == PcieTlpKind.memRead32 ||
                t.kind == PcieTlpKind.memRead64)
              t,
        ];
        expect(reads, isNotEmpty);
        expect(reads.map((t) => t.tag), everyElement(lessThan(28)));
        for (var i = 0; i < 128; i += 8) {
          var want = 0;
          for (var j = 7; j >= 0; j--) {
            want = want << 8 | payload[i + j];
          }
          expect(await b.cpu.read(hbSramBase + 0x100 + i), want, reason: '$i');
        }
        await b.finish();
      },
      timeout: const Timeout(Duration(minutes: 5)),
    );
  });
}
