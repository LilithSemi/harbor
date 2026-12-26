import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import '../../util/pcie_host_bridge_bench.dart';
import '../../util/pcie_host_model.dart';

const _limit = Timeout(Duration(minutes: 3));
const _target = 0x24000000;

typedef _B = HarborPcieHostBridge;

Future<void> _fire(BridgeBench b, int address, int data) async {
  await b.writeReg(_B.registerMsiAddrLow, address);
  await b.writeReg(_B.registerMsiAddrHigh, address >> 32);
  await b.writeReg(_B.registerMsiData, data);
}

Future<BridgeBench> _make([
  HarborFabricKind kind = HarborFabricKind.axi4,
  List<BusAddressRange>? ranges,
  int depth = 8,
]) async {
  final b = await BridgeBench.create(
    BridgeConfig(
      kind: kind,
      barCounters: true,
      forwardRanges: ranges ?? anyForwardAddress,
      forwardDepth: depth,
    ),
  );
  await b.start();
  return b;
}

void main() {
  tearDown(() async => Simulator.reset());

  for (final kind in [HarborFabricKind.axi4, HarborFabricKind.wishbone]) {
    group(kind.name, () {
      test(
        'the registers read back and the rest of the page reads 0',
        () async {
          final b = await _make(kind);
          await _fire(b, 0x24000008, 0x55);
          await b.cycles(30);
          expect(await b.readReg(_B.registerMsiAddrLow), 0x24000008);
          expect(await b.readReg(_B.registerMsiAddrHigh), 0);
          expect(await b.readReg(_B.registerMsiData), 0x55);
          expect(await b.readReg(_B.registerMsiStatus), 0);
          for (final o in [0x80c + 4, 0x900, 0xa00, 0xc00, 0xffc]) {
            expect(await b.readReg(o), 0, reason: '0x${o.toRadixString(16)}');
          }
          final caps = await b.readReg(_B.registerCaps);
          expect(caps >> 21 & 1, 1);
          expect(caps >> 8 & 0xff, 0);
          // MSI_STATUS is read only.
          await b.writeReg(_B.registerMsiStatus, 0xffffffff);
          await b.cycles(10);
          expect(await b.readReg(_B.registerMsiStatus), 0);
          expect(b.forward!.writes, hasLength(1));
          expect(b.host.violations, isEmpty);
          await b.finish();
        },
        timeout: _limit,
      );

      test('a 64 bit write of ADDR_HI and DATA fires', () async {
        final b = await _make(kind);
        await b.writeReg(_B.registerMsiAddrLow, 0x24000100);
        await b.send(
          PcieTlp.memWrite(
            address: hbBar4 + _B.registerMsiAddrHigh,
            data: [0, 0, 0, 0, 0x21, 0x43, 0x65, 0x87],
          ),
        );
        await b.cycles(30);
        final w = b.forward!.writes.single;
        expect((w.address, w.data), (0x24000100, 0x87654321));
        await b.finish();
      }, timeout: _limit);

      test('a forward waits until retired reaches the count of its fire, '
          'also over the wrap', () async {
        final b = await _make(kind);
        b.barAccepted.inject(0x0002);
        b.barRetired.inject(0xfffe);
        await b.cycles(2);
        await _fire(b, _target, 1);
        await b.cycles(30);
        expect(b.forward!.writes, isEmpty);
        expect(await b.readReg(_B.registerMsiStatus), 1 | 1 << 8);
        b.barAccepted.inject(0x0005);
        for (final retired in [0xffff, 0x0000, 0x0001]) {
          b.barRetired.inject(retired);
          await b.cycles(10);
          expect(b.forward!.writes, isEmpty, reason: 'retired $retired');
        }
        b.barRetired.inject(0x0002);
        await b.cycles(20);
        expect(b.forward!.writes, hasLength(1));
        expect(await b.status!.read(_B.statusForced), 0);
        expect(await b.readReg(_B.registerMsiStatus), 0);
        await b.finish();
      }, timeout: _limit);

      test('equal counters release a forward that waits for a count that '
          'is out of reach', () async {
        final b = await _make(kind);
        b.barAccepted.inject(9);
        b.barRetired.inject(4);
        await b.cycles(2);
        await _fire(b, _target + 4, 2);
        await b.cycles(30);
        expect(b.forward!.writes, isEmpty);
        // The completer reset and both counters went to 0.
        b.barAccepted.inject(0);
        b.barRetired.inject(0);
        await b.cycles(20);
        expect(b.forward!.writes, hasLength(1));
        expect(await b.status!.read(_B.statusForced), 1);
        expect(b.top.output('fwd_forced').value.toInt(), 1);
        await b.finish();
      }, timeout: _limit);

      test('a full queue drops a fire and never stalls RX', () async {
        final b = await _make(kind);
        b.forward!.hold = true;
        for (var i = 0; i < 10; i++) {
          await _fire(b, _target + 4 * i, i);
        }
        await b.cycles(40);
        // The head stays in the queue until its write is answered.
        expect(await b.readReg(_B.registerMsiStatus), 1 | 8 << 8);
        expect(await b.status!.read(_B.statusDroppedFull), 2);
        expect(b.forward!.writes, hasLength(1));
        // RX still takes other writes.
        await b.writeReg(_B.registerMboxTimeout, 1234);
        await b.cycles(10);
        expect(await b.readReg(_B.registerMboxTimeout), 1234);
        b.forward!.hold = false;
        await b.cycles(100);
        expect(b.forward!.writes, hasLength(8));
        for (var i = 0; i < 8; i++) {
          expect(
            (b.forward!.writes[i].address, b.forward!.writes[i].data),
            (_target + 4 * i, i),
          );
        }
        expect(await b.readReg(_B.registerMsiStatus), 0);
        await b.finish();
      }, timeout: _limit);

      test('a fabric error is counted and the queue goes on', () async {
        final b = await _make(kind);
        b.forward!.error = true;
        await _fire(b, _target, 1);
        await b.cycles(30);
        expect(b.forward!.writes, hasLength(1));
        expect(await b.status!.read(_B.statusForwardError), 1);
        expect(b.top.output('fwd_error').value.toInt(), 1);
        b.forward!.error = false;
        await _fire(b, _target + 4, 2);
        await b.cycles(30);
        expect(b.forward!.writes, hasLength(2));
        expect(await b.status!.read(_B.statusForwardError), 1);
        expect(await b.readReg(_B.registerMsiStatus), 0);
        await b.finish();
      }, timeout: _limit);

      test('a slow answer holds the next forward', () async {
        final b = await _make(kind);
        b.forward!.delay = 12;
        await _fire(b, _target, 1);
        await _fire(b, _target + 4, 2);
        await b.cycles(150);
        final w = b.forward!.writes;
        expect(w, hasLength(2));
        expect(w[1].cycle, greaterThanOrEqualTo(w[0].ackCycle));
        await b.finish();
      }, timeout: _limit);
    });
  }

  test('an address outside the range is dropped and counted', () async {
    final b = await _make(HarborFabricKind.axi4, const [
      BusAddressRange(_target, 0x1000),
    ]);
    await _fire(b, _target + 0x800, 1);
    await _fire(b, _target - 4, 2);
    await _fire(b, _target + 0x1000, 3);
    await _fire(b, _target + 0xffc, 4);
    await _fire(b, _target + 2, 5);
    await _fire(b, _target + (1 << 32), 6);
    await b.cycles(80);
    expect(
      [for (final w in b.forward!.writes) (w.address, w.data)],
      [(_target + 0x800, 1), (_target + 0xffc, 4)],
    );
    expect(await b.status!.read(_B.statusDroppedRange), 4);
    expect(b.top.output('fwd_dropped_range').value.toInt(), 4);
    expect(await b.status!.read(_B.statusDroppedFull), 0);
    await b.finish();
  }, timeout: _limit);

  test('no range gives any 32 bit aligned address', () async {
    final b = await _make();
    await _fire(b, 0xfffffffc, 1);
    await _fire(b, 0, 2);
    await _fire(b, 1 << 32, 3);
    await b.cycles(60);
    expect(b.forward!.writes.map((w) => w.address), [0xfffffffc, 0]);
    expect(await b.status!.read(_B.statusDroppedRange), 1);
    await b.finish();
  }, timeout: _limit);

  test('a write to MSI_DATA with no byte enable does not fire', () async {
    final b = await _make();
    await _fire(b, _target, 7);
    await b.cycles(30);
    expect(b.forward!.writes, hasLength(1));
    await b.send(
      PcieTlp.memWrite(
        address: hbBar4 + _B.registerMsiData,
        data: [1, 2, 3, 4],
        firstBe: 0,
      ),
    );
    await b.cycles(30);
    expect(b.forward!.writes, hasLength(1));
    expect(await b.readReg(_B.registerMsiData), 7);
    expect(await b.readReg(_B.registerVersion), 2);
    await b.finish();
  }, timeout: _limit);

  test('an address in the second range goes out', () async {
    final b = await _make(HarborFabricKind.axi4, const [
      BusAddressRange(_target, 0x1000),
      BusAddressRange(_target + 0x10000, 0x1000),
    ]);
    await _fire(b, _target + 0x10004, 1);
    await _fire(b, _target + 0x8000, 2);
    await _fire(b, _target + 0x4, 3);
    await b.cycles(60);
    expect(
      [for (final w in b.forward!.writes) (w.address, w.data)],
      [(_target + 0x10004, 1), (_target + 0x4, 3)],
    );
    expect(await b.status!.read(_B.statusDroppedRange), 1);
    await b.finish();
  }, timeout: _limit);

  for (final depth in [1, 3]) {
    test('the queue of depth $depth keeps its order over the wrap', () async {
      final b = await _make(HarborFabricKind.axi4, null, depth);
      var sent = 0;
      for (var round = 0; round < 3; round++) {
        b.forward!.hold = true;
        for (var i = 0; i < depth; i++) {
          await _fire(b, _target + 4 * (sent % 64), sent);
          sent++;
        }
        await b.cycles(30);
        expect(await b.readReg(_B.registerMsiStatus), 1 | depth << 8);
        b.forward!.hold = false;
        await b.cycles(40 * depth);
        expect(await b.readReg(_B.registerMsiStatus), 0);
      }
      expect(
        [for (final w in b.forward!.writes) w.data],
        [for (var i = 0; i < sent; i++) i],
      );
      expect(await b.status!.read(_B.statusDroppedFull), 0);
      await b.finish();
    }, timeout: _limit);
  }

  test('the status page reads the host state, the counts and the '
      'completer inputs', () async {
    final b = await _make();
    final s = b.status!;
    expect(await s.read(_B.statusHost), 0);
    expect(await s.read(_B.statusMboxTimeout), _B.mboxTimeoutReset);
    expect(await s.read(_B.statusWedged), 0);
    expect(await s.read(_B.statusWriteFullStalls), 0);
    b.barWedged.inject(1);
    b.barStalls.inject(0x1234);
    await b.cycles(2);
    expect(await s.read(_B.statusWedged), 1);
    expect(await s.read(_B.statusWriteFullStalls), 0x1234);
    await b.mboxSetup(size: 0);
    await b.cycles(10);
    expect(await s.read(_B.statusHost), 0);
    await b.mboxSetup(size: 8);
    await b.cycles(10);
    expect(await s.read(_B.statusHost), 1);
    await b.writeReg(_B.registerMboxTimeout, 777);
    await b.cycles(10);
    expect(await s.read(_B.statusMboxTimeout), 777);
    // Other offsets read 0 and a write changes nothing.
    for (final o in [0x008, 0x00c, 0x028, 0x100, 0xffc]) {
      expect(await s.read(o), 0, reason: '0x${o.toRadixString(16)}');
    }
    await s.write(_B.statusDroppedFull, 0xffff);
    await s.write(_B.statusHost, 0);
    expect(await s.read(_B.statusDroppedFull), 0);
    expect(await s.read(_B.statusHost), 1);
    await b.finish();
  }, timeout: _limit);

  test('a bridge with no forward has no MSI registers', () async {
    final b = await BridgeBench.create(const BridgeConfig(forwardDepth: 0));
    await b.start();
    expect(b.forward, isNull);
    expect(b.dut.interfaces.containsKey('forward'), isFalse);
    expect(await b.readReg(_B.registerCaps) >> 21 & 1, 0);
    await b.writeReg(_B.registerMsiData, 5);
    await b.cycles(10);
    expect(await b.readReg(_B.registerMsiData), 0);
    expect(await b.readReg(_B.registerMsiStatus), 0);
    await b.finish();
  }, timeout: _limit);

  test('a bridge with no status page has no status slave', () async {
    final b = await BridgeBench.create(const BridgeConfig(status: false));
    await b.start();
    expect(b.status, isNull);
    expect(b.dut.secondarySlaves.map((s) => s.busInterfaceName), [
      'mem',
      'pref',
    ]);
    await b.finish();
  }, timeout: _limit);

  test('a bad depth or range fails the build', () {
    HarborPcieHostBridge make({
      int depth = 8,
      List<BusAddressRange>? ranges = anyForwardAddress,
      int? addressWidth,
      int? statusBase,
    }) => HarborPcieHostBridge(
      clk: Logic(),
      reset: Logic(),
      completerId: Logic(width: 16),
      maxPayload: Logic(width: 3),
      maxReadRequest: Logic(width: 3),
      busMasterEnable: Logic(),
      cplUnclaimed: Logic(width: 16),
      rx: HarborPcieStream(width: 64, name: 'rx'),
      tx: HarborPcieStream(width: 64, name: 'tx'),
      clockHz: hbClockHz,
      forwardDepth: depth,
      forwardRanges: ranges,
      addressWidth: addressWidth,
      statusBase: statusBase,
    );
    expect(() => make(depth: 256), throwsRangeError);
    expect(() => make(depth: -1), throwsRangeError);
    expect(
      () => make(ranges: const [BusAddressRange(0, 0)]),
      throwsArgumentError,
    );
    expect(
      () => make(
        ranges: const [BusAddressRange(0x30000000, 0x20000000)],
        addressWidth: 30,
      ),
      throwsArgumentError,
    );
    // With no address width the forward port has 32 bits.
    expect(
      () => make(ranges: const [BusAddressRange(0x100000000, 0x1000)]),
      throwsArgumentError,
    );
    // An MSI forward needs its ranges.
    expect(() => make(ranges: null), throwsArgumentError);
    make(depth: 0, ranges: null);
    expect(() => make(statusBase: 0x1800), throwsArgumentError);
    make(depth: 1);
    make(depth: 255);
  });
}
