import 'dart:math';

import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../../bus/port/fabric_kind.dart';
import '../../bus/port/memory_port.dart';
import '../../bus/port/memory_waist.dart';
import 'pcie_bank_ram.dart';
import 'pcie_endpoint.dart';
import 'pcie_stream.dart';

/// Gives the host access to local memory through a memory BAR.
///
/// The BAR offset of a request is its address modulo [barBytes]. The fabric
/// address is [memoryOffset] plus that offset. The block does one TLP at a
/// time, in order:
///
/// - A memory write goes into a buffer, then to the fabric as INCR bursts.
///   A burst does not cross a 4 KB boundary and has at most 256 beats. The
///   block waits for each write response before it continues. A write that
///   gets a fabric error, a poisoned write and a write longer than
///   [maxPayloadBytes] are dropped and counted in `write_errors`.
/// - Each wait for the memory has a limit of [timeoutCycles] cycles with no
///   progress. On a timeout a write is dropped and counted in `write_errors`
///   and `timeout_errors`. Bursts of the write that were already sent stay
///   in the memory, so the write can be partial. A read gets one completion
///   with status CA for the rest of the request and is counted in
///   `timeout_errors`. The block sends the write data that the memory still
///   expects with no byte strobes, and it reads and discards late responses.
///   While it does this, `wedged` is high and new BAR requests are
///   answered at once: writes are dropped and counted in `write_errors`, and
///   reads get a completion with status CA.
/// - A memory read is answered by completions. The first ends at the read
///   completion boundary, the next ones have the maximum payload size, and
///   the last ends at the end of the request. The block reads one
///   completion from the fabric into the buffer before it sends it. If a
///   fabric read fails, the block sends one completion with status CA for
///   the rest of the request.
/// - Other non-posted requests get a completion with status UR. Other
///   packets are dropped.
///
/// With [registerMode], the block serves a register window. Each DW of a
/// request is one single-beat fabric access, in rising address order, and
/// a multi-DW packet is a sequence of such accesses. A write access waits
/// for its response before the next access. Each fabric read happens once
/// and nothing is read ahead. A fabric access has the size of one DW, and
/// on a wide fabric only the lane of that DW has byte strobes. A request
/// longer than [maxPayloadBytes] is not sent to the fabric: a write is
/// dropped and counted in `write_errors`, and a read gets one completion
/// with status CA. A DW with no byte enable is not sent to the fabric. A
/// write skips it and a read gets 0 for it.
///
/// `max_payload` uses the CFGDEVCONTROLMAXPAYLOAD encoding. The block uses
/// the smaller of it and [maxPayloadBytes].
class HarborPcieMemoryCompleter extends BridgeModule {
  /// Stream width in bits.
  final int width;

  /// Fabric data width in bits, 32, 64 or 128.
  final int dataWidth;

  /// Fabric byte address width.
  final int addressWidth;

  /// BAR size in bytes, a power of two of at least 4 KB.
  final int barBytes;

  /// Fabric address of BAR offset 0.
  final int memoryOffset;

  /// Bit in `rx_user` that marks a hit on the BAR.
  final int barHitBit;

  /// Size of the buffer, the largest write payload and completion payload.
  /// The default is 256, or 16 with [registerMode]. With [registerMode] it
  /// is a power of two from 8 to 128.
  final int maxPayloadBytes;

  /// High to serve registers with single-beat accesses, see the class
  /// description.
  final bool registerMode;

  /// Fabric kind of the memory port.
  final HarborFabricKind fabricKind;

  /// The memory master port.
  late final HarborMemoryMasterPort memory;

  /// Cycles without progress that a wait for the memory can last. A value of
  /// 8192 is 131 us at 62.5 MHz and 65 us at 125 MHz.
  final int timeoutCycles;

  /// Count of dropped writes. It stops at 0xffff.
  Logic get writeErrors => output('write_errors');

  /// Count of timeouts. It stops at 0xffff.
  Logic get timeoutErrors => output('timeout_errors');

  /// High while the block clears a request that the memory did not answer.
  Logic get memoryWedged => output('wedged');

  HarborPcieMemoryCompleter({
    required Logic clk,
    required Logic reset,
    required Logic maxPayload,
    required Logic rcb128,
    required Logic completerId,
    required HarborPcieStream rx,
    required HarborPcieStream tx,
    this.fabricKind = HarborFabricKind.axi4,
    this.dataWidth = 64,
    this.addressWidth = 32,
    HarborPcieEndpointConfig? endpointConfig,
    int? barBytes,
    this.memoryOffset = 0,
    int? barHitBit,
    int? maxPayloadBytes,
    this.registerMode = false,
    this.timeoutCycles = 8192,
    String? name,
  }) : width = rx.width,
       maxPayloadBytes = maxPayloadBytes ?? (registerMode ? 16 : 256),
       barHitBit = _hitBit(endpointConfig, barHitBit),
       barBytes = _barSize(
         endpointConfig,
         barBytes,
         _hitBit(endpointConfig, barHitBit),
       ),
       super(
         'HarborPcieMemoryCompleter_W${rx.width}_D${dataWidth}_A$addressWidth'
         '_${fabricKind.name}'
         '_S${_barSize(endpointConfig, barBytes, _hitBit(endpointConfig, barHitBit)).toRadixString(16)}'
         '_O${memoryOffset.toRadixString(16)}'
         '_B${_hitBit(endpointConfig, barHitBit)}'
         '_P${maxPayloadBytes ?? (registerMode ? 16 : 256)}'
         '${registerMode ? '_R' : ''}_T$timeoutCycles',
         name: name ?? 'pcie_memory_completer',
       ) {
    _validate(tx);

    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    maxPayload = addInput('max_payload', maxPayload, width: 3);
    rcb128 = addInput('rcb_128', rcb128);
    completerId = addInput('completer_id', completerId, width: 16);
    // A register stage on RX keeps the request decode away from the
    // endpoint and the router decode.
    final rxIn = HarborPcieStream.addSink(this, rx);
    final rxs = HarborPcieStream(width: width, name: 'rx_reg');
    HarborPcieStreamRegister(
      clk: clk,
      reset: reset,
      upstream: rxIn,
      downstream: rxs,
      name: 'rx_register',
    );
    // A register stage on TX keeps the completion beat logic away from the
    // router mux and the endpoint.
    final txOut = HarborPcieStream.addSource(this, tx);
    final txs = HarborPcieStream(width: width, name: 'tx_reg');
    HarborPcieStreamRegister(
      clk: clk,
      reset: reset,
      upstream: txs,
      downstream: txOut,
      name: 'tx_register',
    );

    memory = HarborMemoryMasterPort.create(
      module: this,
      name: 'memory',
      kind: fabricKind,
      config: HarborMemoryWaistConfig(
        addressWidth: addressWidth,
        dataWidth: dataWidth,
      ),
      clk: clk,
      reset: reset,
    );
    _build(clk, reset, maxPayload, rcb128, completerId, rxs, txs);
  }

  /// The BAR size: the size of the BAR that [hitBit] marks in [endpoint]
  /// when it is given, else [barBytes], else 16 MB. With both, they must be
  /// equal.
  static int _barSize(
    HarborPcieEndpointConfig? endpoint,
    int? barBytes,
    int hitBit,
  ) {
    if (endpoint == null) return barBytes ?? 16 << 20;
    final isBar4 = hitBit == _bar4Bit;
    final size = isBar4 ? endpoint.bar4Bytes : endpoint.bar2Bytes;
    if (size == 0) {
      throw ArgumentError('the endpoint config has no BAR${isBar4 ? 4 : 2}');
    }
    if (barBytes != null && barBytes != size) {
      throw ArgumentError.value(
        barBytes,
        'barBytes',
        'differs from the endpoint BAR${isBar4 ? 4 : 2} size $size',
      );
    }
    return size;
  }

  static final _bar2Bit = HarborPcieStream.userBar2.bitLength - 1;
  static final _bar4Bit = HarborPcieStream.userBar4.bitLength - 1;

  /// The BAR hit bit: [barHitBit] when it is given, else the BAR2 bit. With
  /// [endpoint], the bit must be the BAR2 bit or the BAR4 bit.
  static int _hitBit(HarborPcieEndpointConfig? endpoint, int? barHitBit) {
    if (endpoint == null) return barHitBit ?? _bar2Bit;
    if (barHitBit != null && barHitBit != _bar2Bit && barHitBit != _bar4Bit) {
      throw ArgumentError.value(
        barHitBit,
        'barHitBit',
        'the endpoint BAR hit bit is $_bar2Bit or $_bar4Bit',
      );
    }
    return barHitBit ?? _bar2Bit;
  }

  static int _log2(int v) => v.bitLength - 1;
  static bool _pow2(int v) => v > 0 && v & (v - 1) == 0;

  void _validate(HarborPcieStream tx) {
    if (tx.width != width) {
      throw ArgumentError('tx width ${tx.width} differs from rx width $width');
    }
    if (![32, 64, 128].contains(dataWidth)) {
      throw ArgumentError.value(dataWidth, 'dataWidth', 'must be 32/64/128');
    }
    if (addressWidth < 12 || addressWidth > 64) {
      throw RangeError.range(addressWidth, 12, 64, 'addressWidth');
    }
    if (!_pow2(barBytes) || barBytes < 4096) {
      throw ArgumentError.value(barBytes, 'barBytes', 'power of two >= 4096');
    }
    final minPayload = registerMode ? 8 : 128;
    final maxPayload = registerMode ? 128 : 4096;
    if (!_pow2(maxPayloadBytes) ||
        maxPayloadBytes < minPayload ||
        maxPayloadBytes > maxPayload) {
      throw ArgumentError.value(
        maxPayloadBytes,
        'maxPayloadBytes',
        'power of two from $minPayload to $maxPayload',
      );
    }
    if (memoryOffset < 0 || memoryOffset % 4 != 0) {
      throw ArgumentError.value(memoryOffset, 'memoryOffset', 'DW aligned');
    }
    if (BigInt.from(memoryOffset) + BigInt.from(barBytes) >
        BigInt.one << addressWidth) {
      throw ArgumentError('the BAR does not fit in $addressWidth bits');
    }
    if (timeoutCycles < 16) {
      throw ArgumentError.value(timeoutCycles, 'timeoutCycles', 'at least 16');
    }
    if (barHitBit < 2 || barHitBit > 8) {
      throw RangeError.range(barHitBit, 2, 8, 'barHitBit');
    }
  }

  void _build(
    Logic clk,
    Logic reset,
    Logic maxPayload,
    Logic rcb128,
    Logic completerId,
    HarborPcieStream rxs,
    HarborPcieStream txs,
  ) {
    final mem = memory.waist;
    final aw = addressWidth;
    final n = width ~/ 32;
    final dpb = dataWidth ~/ 32;
    final dpbLog = _log2(dpb);
    // Buffer entries per fabric beat. In register mode a beat is one DW.
    final bdpb = registerMode ? 1 : dpb;
    final bdpbLog = _log2(bdpb);
    final beatBytes = dataWidth ~/ 8;
    final sizeLog = _log2(beatBytes);
    final maxDw = maxPayloadBytes ~/ 4;
    final entries = maxDw + bdpb;
    final barBits = _log2(barBytes);
    final idxW = (entries + 8).bitLength + 1;
    final maxCode = registerMode ? 0 : _log2(maxPayloadBytes ~/ 128);

    const sRx = 0;
    const sDecode = 1;
    const sChunk = 2;
    const sReq = 3;
    const sWdata = 4;
    const sWresp = 5;
    const sRdata = 6;
    const sTx = 7;
    const statusUr = 1;
    const statusCa = 4;

    final state = Logic(name: 'state', width: 3);
    Logic inState(int s) => state.eq(Const(s, width: 3));

    final capture = HarborPcieHeaderCapture(
      clk: clk,
      reset: reset,
      stream: rxs,
    );
    final header = capture.header;

    // Header fields, kept from the header beat.
    final hFmtType = Logic(name: 'h_fmt_type', width: 8);
    final hLenDw = Logic(name: 'h_len_dw', width: 11);
    final hFirstBe = Logic(name: 'h_first_be', width: 4);
    final hLastBe = Logic(name: 'h_last_be', width: 4);
    final hReqId = Logic(name: 'h_req_id', width: 16);
    final hTag = Logic(name: 'h_tag', width: 8);
    final hTc = Logic(name: 'h_tc', width: 3);
    final hAttr = Logic(name: 'h_attr', width: 2);
    final hPoison = Logic(name: 'h_poison');
    final hHit = Logic(name: 'h_hit');
    final hBarOff = Logic(name: 'h_bar_off', width: barBits);

    // RX payload fill.
    final pastHeader = Logic(name: 'past_header');
    final rxBase = Logic(name: 'rx_base', width: idxW);

    // Fabric operation.
    final opWrite = Logic(name: 'op_write');
    final lane0 = Logic(name: 'lane0', width: 2);
    final opDw = Logic(name: 'op_dw', width: 11);
    final curAddr = Logic(name: 'cur_addr', width: aw);
    final beatsLeft = Logic(name: 'beats_left', width: 12);
    final burstLeft = Logic(name: 'burst_left', width: 9);
    final word = Logic(name: 'word', width: idxW);
    final fabErr = Logic(name: 'fab_err');

    // Read request progress. Page values are offsets in the 4 KB page.
    final rdA = Logic(name: 'rd_a', width: 12);
    final rdEnd = Logic(name: 'rd_end', width: 12);
    final rdStop = Logic(name: 'rd_stop', width: 12);
    final rdFirst = Logic(name: 'rd_first');
    final rdRemaining = Logic(name: 'rd_remaining', width: 13);
    final rdStart = Logic(name: 'rd_start', width: 13);
    final rdFab = Logic(name: 'rd_fab', width: aw);
    final cDw = Logic(name: 'c_dw', width: 11);
    final cplStatus = Logic(name: 'cpl_status', width: 3);
    final txT = Logic(name: 'tx_t', width: 12);
    final txBase = Logic(name: 'tx_base', width: idxW);

    final errCount = Logic(name: 'err_count', width: 16);
    addOutput('write_errors', width: 16) <= errCount;
    final tmoCount = Logic(name: 'tmo_count', width: 16);
    addOutput('timeout_errors', width: 16) <= tmoCount;
    // Abandoned bursts whose responses have not come. Responses of one
    // ID are in order, so the oldest responses belong to these.
    // A timeout drains the bus before new work starts, so each count is 0 or 1.
    final orphanB = Logic(name: 'orphan_b');
    final orphanR = Logic(name: 'orphan_r');
    final owed = Logic(name: 'owed', width: 9);
    final tmoWait = Logic(name: 'tmo_wait', width: _log2(timeoutCycles) + 1);

    Logic laneOf(Logic addr) => bdpb == 1
        ? Const(0, width: 2)
        : addr.slice(3, 2) & Const(dpb - 1, width: 2);

    // RX side.
    final inRx = inState(sRx);
    rxs.ready <= inRx;
    final rxFire = rxs.valid & rxs.ready;
    final hdrFire = capture.headerValid & rxs.ready;
    final addrComb = tlpAddress(header);
    final fabComb =
        (Const(memoryOffset, width: aw) +
                addrComb.slice(barBits - 1, 0).zeroExtend(aw))
            .named('fab_comb');
    final lane0Comb = laneOf(fabComb);
    final payloadFire = inRx & rxFire & pastHeader;

    // Decode.
    final type = hFmtType.slice(4, 0);
    final hasData = hFmtType[6];
    final isMRd = type.eq(0) & ~hasData;
    final isMWr = type.eq(0) & hasData;
    final nonPosted =
        (type.eq(0) | type.eq(1)) & ~hasData |
        type.eq(2) |
        type.eq(4) |
        type.eq(5) |
        (type.eq(0x0c) | type.eq(0x0d) | type.eq(0x0e)) & hasData;
    final tooLong = hLenDw.gt(Const(maxDw, width: 11));
    final fabStart = (Const(memoryOffset, width: aw) + hBarOff.zeroExtend(aw))
        .named('fab_start');

    Logic firstSet(Logic be) => mux(
      be[0],
      Const(0, width: 2),
      mux(
        be[1],
        Const(1, width: 2),
        mux(
          be[2],
          Const(2, width: 2),
          mux<Logic>(be[3], Const(3, width: 2), Const(0, width: 2)),
        ),
      ),
    );
    final fe = firstSet(hFirstBe);
    final tailBe = mux(hLenDw.eq(1), hFirstBe, hLastBe);
    final tailTrim = mux(
      tailBe[3],
      Const(0, width: 2),
      mux(
        tailBe[2],
        Const(1, width: 2),
        mux(
          tailBe[1],
          Const(2, width: 2),
          mux<Logic>(tailBe[0], Const(3, width: 2), Const(0, width: 2)),
        ),
      ),
    );
    final aByte = hBarOff.slice(11, 0).zeroExtend(13);
    final begin = (aByte + fe.zeroExtend(13)).named('rd_begin');
    final zeroLen = hLenDw.eq(1) & hFirstBe.eq(0);
    final endByte = mux(
      zeroLen,
      begin + 1,
      aByte + (hLenDw.zeroExtend(13) << 2) - tailTrim.zeroExtend(13),
    ).named('rd_end_byte');
    final aDw = hBarOff.slice(11, 2).zeroExtend(12);

    // Completion split.
    final rcbDw = mux<Logic>(
      rcb128,
      Const(32, width: 12),
      Const(16, width: 12),
    );
    final mpsCode = mux(
      maxPayload.gt(Const(maxCode, width: 3)),
      Const(maxCode, width: 3),
      maxPayload,
    );
    final mpsDw = registerMode
        ? Const(maxDw, width: 12)
        : Const(32, width: 12) << mpsCode;
    final bound = mux(
      rdFirst,
      (rdA & ~(rcbDw - 1)) + rcbDw,
      rdA + mpsDw,
    ).named('rd_bound');
    final stop = mux(bound.lt(rdEnd), bound, rdEnd).named('rd_stop_next');
    final chunkDw = (stop - rdA).slice(10, 0);

    // Fabric bursts.
    final to4k =
        (Const(0x1000, width: 13) - curAddr.slice(11, 0).zeroExtend(13)) >>
        sizeLog;
    final left13 = beatsLeft.zeroExtend(13);
    final cap = mux(to4k.lt(256), to4k, Const(256, width: 13));
    final burst = registerMode
        ? Const(1, width: 13)
        : mux(left13.lt(cap), left13, cap).named('burst');
    final stepLog = registerMode ? 2 : sizeLog;
    // Lane of the DW that the last access uses on a wide fabric.
    final accLane = registerMode && dpb > 1
        ? Logic(name: 'acc_lane', width: 2)
        : Const(0, width: 2);

    // High in register mode for a DW with no byte enable.
    final skipAccess = registerMode ? Logic(name: 'skip_access') : Const(0);
    mem.reqValid <=
        (registerMode ? inState(sReq) & ~skipAccess : inState(sReq));
    mem.reqId <= Const(0, width: mem.config.idWidth);
    mem.reqWrite <= opWrite;
    mem.reqAddr <= curAddr;
    mem.reqLen <= (burst - 1).slice(HarborMemoryWaistConfig.lenWidth - 1, 0);
    mem.reqSize <= Const(stepLog, width: HarborMemoryWaistConfig.sizeWidth);
    mem.reqBurst <=
        Const(
          HarborMemoryBurst.incr.value,
          width: HarborMemoryWaistConfig.burstWidth,
        );
    mem.reqExclusive <= Const(0);
    final reqFire = mem.reqValid & mem.reqReady;

    // Entries of the payload buffer from the read start of the last cycle.
    final banks = max(n, bdpb);
    final window = [
      for (var k = 0; k < banks; k++) Logic(name: 'payload_lane_$k', width: 32),
    ];

    final strobes = <Logic>[];
    for (var l = 0; l < bdpb; l++) {
      final p = (word << bdpbLog) + l;
      final k = p - lane0.zeroExtend(idxW);
      final kExt = k.zeroExtend(idxW + 11);
      final inRange =
          p.gte(lane0.zeroExtend(idxW)) & kExt.lt(opDw.zeroExtend(idxW + 11));
      final be = mux(
        k.eq(0),
        hFirstBe,
        mux(
          kExt.eq((opDw - 1).zeroExtend(idxW + 11)),
          hLastBe,
          Const(0xf, width: 4),
        ),
      );
      strobes.add(mux(inRange, be, Const(0, width: 4)));
    }
    if (registerMode) {
      final cur = rdA + word.zeroExtend(12);
      final rdBe = mux(
        cur.eq(aDw),
        hFirstBe,
        mux((cur + 1).eq(rdEnd), hLastBe, Const(0xf, width: 4)),
      );
      skipAccess <= inState(sReq) & mux(opWrite, strobes[0], rdBe).eq(0);
    }
    final skipRead = registerMode ? skipAccess & ~opWrite : Const(0);
    final drainW = owed.neq(0);
    mem.wdataValid <= inState(sWdata) | drainW;
    // Bytes with no strobe are driven 0.
    final strb = registerMode
        ? [
            for (var l = dpb - 1; l >= 0; l--)
              mux(accLane.eq(l), strobes[0], Const(0, width: 4)),
          ].concat()
        : strobes.rconcat();
    final raw = registerMode
        ? [
            for (var l = dpb - 1; l >= 0; l--)
              mux(accLane.eq(l), window[0], Const(0, width: 32)),
          ].concat()
        : [for (var l = dpb - 1; l >= 0; l--) window[l]].concat();
    final liveData = [
      for (var b = beatBytes - 1; b >= 0; b--)
        mux(strb[b], raw.slice(8 * b + 7, 8 * b), Const(0, width: 8)),
    ].concat();
    // The beat offered at a timeout stays unchanged until the bus takes it.
    final heldData = Logic(name: 'held_data', width: 8 * beatBytes);
    final heldStrb = Logic(name: 'held_strb', width: beatBytes);
    final heldBeat = Logic(name: 'held_beat');
    mem.wdataData <=
        mux(
          drainW,
          mux(heldBeat, heldData, Const(0, width: 8 * beatBytes)),
          liveData,
        );
    mem.wdataStrb <=
        mux(drainW, mux(heldBeat, heldStrb, Const(0, width: beatBytes)), strb);
    mem.wdataLast <= mux(drainW, owed.eq(1), burstLeft.eq(1));
    final wFire = mem.wdataValid & mem.wdataReady & ~drainW;
    final owedFire = mem.wdataValid & mem.wdataReady & drainW;
    final drainB = orphanB.neq(0);
    final drainR = orphanR.neq(0);
    mem.wrespReady <= inState(sWresp) | drainB;
    mem.rdataReady <= inState(sRdata) | drainR;
    final bFire = mem.wrespValid & inState(sWresp) & ~drainB;
    final rFire = mem.rdataValid & inState(sRdata) & ~drainR;
    final waiting =
        inState(sReq) | inState(sWdata) | inState(sWresp) | inState(sRdata);
    final progress = reqFire | wFire | bFire | rFire;
    final dead = drainB | drainR | drainW;
    addOutput('wedged') <= dead;
    final timeout = waiting & ~progress & tmoWait.eq(timeoutCycles - 1);

    // TX side.
    final cplData = cplStatus.eq(0);
    final dw0 = [
      mux<Logic>(cplData, Const(0x4a, width: 8), Const(0x0a, width: 8)),
      Const(0, width: 1),
      hTc,
      Const(0, width: 6),
      hAttr,
      Const(0, width: 2),
      mux(cplData, cDw.slice(9, 0), Const(0, width: 10)),
    ].concat();
    final dw1 = [
      completerId,
      cplStatus,
      Const(0, width: 1),
      rdRemaining.slice(11, 0),
    ].concat();
    final dw2 = [
      hReqId,
      hTag,
      Const(0, width: 1),
      rdStart.slice(6, 0),
    ].concat();
    // The packet length in DWs is a register, loaded when the engine goes
    // to the TX state.
    final totalDw = Logic(name: 'tx_total', width: 12);
    final txLanes = <Logic>[];
    final txKeep = <Logic>[];
    for (var i = 0; i < n; i++) {
      final t = txT + i;
      Logic value = tlpSwapBytes(window[i]);
      for (var h = 2; h >= 0; h--) {
        if (h % n != i) continue;
        value = mux(t.eq(h), [dw0, dw1, dw2][h], value);
      }
      final live = t.lt(totalDw);
      txLanes.add(mux(live, value, Const(0, width: 32)));
      txKeep.add(live.replicate(4));
    }
    final txLast = (txT + n).gte(totalDw);
    txs.data <= txLanes.rconcat();
    txs.keep <= txKeep.rconcat();
    txs.last <= txLast;
    // With more than 3 lanes the first beat has payload. The buffer can
    // write that payload in the last cycle before the TX state, so the
    // first beat waits one cycle for the read.
    final txPrimed = Logic(name: 'tx_primed');
    Sequential(clk, [txPrimed < ~reset & inState(sTx)]);
    txs.valid <= inState(sTx) & (n > 3 ? txPrimed : Const(1));
    txs.user <= Const(0, width: HarborPcieStream.userWidth);
    final txFire = txs.valid & txs.ready;

    // The payload buffer. RX writes in the RX state and fabric reads write
    // in the read data state. The read address leads the TX beat and the
    // write data beat by one cycle.
    final inRdata = inState(sRdata);
    final hdrWrite = inRx & hdrFire & capture.payloadInHeaderBeat;
    final rdataWrite = inRdata & rFire;
    final rdSel = registerMode ? inRdata | skipRead : inRdata;
    // In register mode the read data DW is the lane of the last access.
    final rdataLane = registerMode && dpb > 1
        ? accLane.slice(dpbLog - 1, 0).selectFrom([
            for (var l = 0; l < dpb; l++)
              mem.rdataData.slice(32 * l + 31, 32 * l),
          ])
        : null;
    final rxLanes = [
      for (var i = 0; i < n; i++)
        tlpSwapBytes(rxs.data.slice(32 * i + 31, 32 * i)),
    ];
    final txBaseNext = mux(
      inState(sTx),
      mux(txFire & ~txLast, txBase + n, txBase),
      lane0.zeroExtend(idxW) - 3,
    );
    final wordNext = mux(wFire, word + 1, word);
    final payload = HarborPcieWindowBuffer(
      clk,
      entries: entries,
      banks: banks,
      wrEn: registerMode
          ? hdrWrite | payloadFire | rdataWrite | skipRead
          : hdrWrite | payloadFire | rdataWrite,
      wrStart: mux(
        rdSel,
        word << bdpbLog,
        mux(hdrWrite, lane0Comb.zeroExtend(idxW), rxBase),
      ),
      wrCount: mux(
        rdSel,
        Const(bdpb, width: 3),
        mux<Logic>(hdrWrite, Const(1, width: 3), Const(n, width: 3)),
      ),
      wrLanes: [
        for (var k = 0; k < banks; k++)
          mux(
            rdSel,
            k < bdpb
                ? (registerMode
                      ? mux(
                          skipRead,
                          Const(0, width: 32),
                          rdataLane ?? mem.rdataData.slice(32 * k + 31, 32 * k),
                        )
                      : rdataLane ?? mem.rdataData.slice(32 * k + 31, 32 * k))
                : Const(0, width: 32),
            k == 0
                ? mux(
                    hdrWrite,
                    tlpSwapBytes(capture.firstPayloadDw),
                    rxLanes[0],
                  )
                : (k < n ? rxLanes[k] : Const(0, width: 32)),
          ),
      ],
      rdStart: mux(inState(sTx) | rdSel, txBaseNext, wordNext << bdpbLog),
      name: 'payload',
    );
    for (var k = 0; k < banks; k++) {
      window[k] <= payload.window[k];
    }

    List<Conditional> countError() => [
      If(~errCount.and(), then: [errCount < errCount + 1]),
    ];

    List<Conditional> startOp(Logic start, Logic dw) {
      final l0 = laneOf(start);
      return [
        lane0 < l0,
        opDw < dw,
        curAddr <
            (registerMode ? start : start & ~Const(beatBytes - 1, width: aw)),
        beatsLeft <
            ((l0.zeroExtend(12) + dw.zeroExtend(12) + (bdpb - 1)) >> bdpbLog),
        word < 0,
        fabErr < 0,
      ];
    }

    List<Conditional> orphanUpdate(Logic count, Logic add, Logic drained) => [
      If(
        add & ~drained,
        then: [count < 1],
        orElse: [
          If(drained & ~add, then: [count < 0]),
        ],
      ),
    ];

    List<Conditional> readAbort() => [
      cplStatus < statusCa,
      txT < 0,
      totalDw < 3,
      txBase < lane0.zeroExtend(idxW) - 3,
      state < sTx,
    ];

    Sequential(clk, [
      If(
        reset,
        then: [
          orphanB < 0,
          orphanR < 0,
          owed < 0,
          heldBeat < 0,
          tmoWait < 0,
          tmoCount < 0,
          state < sRx,
          pastHeader < 0,
          rxBase < 0,
          errCount < 0,
          opWrite < 0,
          cplStatus < 0,
          txT < 0,
          totalDw < 3,
        ],
        orElse: [
          If(
            ~waiting | progress,
            then: [tmoWait < 0],
            orElse: [tmoWait < tmoWait + 1],
          ),
          ...orphanUpdate(
            orphanB,
            timeout & (inState(sWresp) | inState(sWdata)),
            mem.wrespValid & mem.wrespReady & drainB,
          ),
          If(
            timeout & inState(sWdata),
            then: [
              owed < burstLeft,
              heldBeat < 1,
              heldData < liveData,
              heldStrb < strb,
            ],
            orElse: [
              If(owedFire, then: [owed < owed - 1, heldBeat < 0]),
            ],
          ),
          ...orphanUpdate(
            orphanR,
            timeout & inState(sRdata),
            mem.rdataValid & mem.rdataReady & drainR & mem.rdataLast,
          ),
          If(
            timeout,
            then: [
              tmoWait < 0,
              If(~tmoCount.and(), then: [tmoCount < tmoCount + 1]),
              If(opWrite, then: [...countError(), state < sRx]),
              If(~opWrite, then: [...readAbort()]),
            ],
          ),
          Case(state, [
            CaseItem(Const(sRx, width: 3), [
              If(
                hdrFire,
                then: [
                  hFmtType < tlpFmtType(header),
                  hLenDw <
                      mux(
                        tlpLength(header).eq(0),
                        Const(1024, width: 11),
                        tlpLength(header).zeroExtend(11),
                      ),
                  hFirstBe < tlpFirstBe(header),
                  hLastBe < tlpLastBe(header),
                  hReqId < tlpRequesterId(header),
                  hTag < tlpTag(header),
                  hTc < header.slice(22, 20),
                  hAttr < header.slice(13, 12),
                  hPoison < tlpPoisoned(header),
                  hHit < rxs.user[barHitBit],
                  hBarOff < addrComb.slice(barBits - 1, 0),
                  rxBase <
                      lane0Comb.zeroExtend(idxW) +
                          mux<Logic>(
                            tlpIs4Dw(header),
                            Const(0, width: idxW),
                            Const(1, width: idxW),
                          ),
                  pastHeader < ~rxs.last,
                ],
                orElse: [
                  If(payloadFire, then: [rxBase < rxBase + n]),
                  If(rxFire & rxs.last, then: [pastHeader < 0]),
                ],
              ),
              If(rxFire & rxs.last, then: [state < sDecode]),
            ]),
            CaseItem(Const(sDecode, width: 3), [
              If.block([
                Iff(hHit & isMWr, [
                  If(
                    hPoison | tooLong | dead,
                    then: [...countError(), state < sRx],
                    orElse: [
                      ...startOp(fabStart, hLenDw),
                      opWrite < 1,
                      state < sReq,
                    ],
                  ),
                ]),
                ElseIf(hHit & isMRd, [
                  rdA < aDw,
                  rdEnd < aDw + hLenDw.zeroExtend(12),
                  rdFirst < 1,
                  rdRemaining < endByte - begin,
                  rdStart < begin,
                  rdFab < fabStart,
                  opWrite < 0,
                  If(
                    registerMode ? dead | tooLong : dead,
                    then: [...readAbort()],
                    orElse: [state < sChunk],
                  ),
                ]),
                ElseIf(nonPosted, [
                  cplStatus < statusUr,
                  rdRemaining < 4,
                  rdStart < 0,
                  cDw < 0,
                  txT < 0,
                  totalDw < 3,
                  state < sTx,
                ]),
                Else([state < sRx]),
              ]),
            ]),
            CaseItem(Const(sChunk, width: 3), [
              cDw < chunkDw,
              rdStop < stop,
              ...startOp(rdFab, chunkDw),
              state < sReq,
            ]),
            CaseItem(Const(sReq, width: 3), [
              if (registerMode)
                If(
                  skipAccess,
                  then: [
                    word < word + 1,
                    beatsLeft < beatsLeft - 1,
                    curAddr < curAddr + 4,
                    If(
                      beatsLeft.eq(1),
                      then: [
                        If(
                          opWrite,
                          then: [state < sRx],
                          orElse: [
                            cplStatus < 0,
                            txT < 0,
                            totalDw < cDw.zeroExtend(12) + 3,
                            txBase < lane0.zeroExtend(idxW) - 3,
                            state < sTx,
                          ],
                        ),
                      ],
                    ),
                  ],
                ),
              If(
                reqFire,
                then: [
                  burstLeft < burst.slice(8, 0),
                  beatsLeft < beatsLeft - burst.slice(11, 0),
                  curAddr < curAddr + (burst.zeroExtend(aw) << stepLog),
                  if (registerMode && dpb > 1)
                    accLane < curAddr.slice(3, 2) & Const(dpb - 1, width: 2),
                  state <
                      mux<Logic>(
                        opWrite,
                        Const(sWdata, width: 3),
                        Const(sRdata, width: 3),
                      ),
                ],
              ),
            ]),
            CaseItem(Const(sWdata, width: 3), [
              If(
                wFire,
                then: [
                  word < word + 1,
                  burstLeft < burstLeft - 1,
                  If(burstLeft.eq(1), then: [state < sWresp]),
                ],
              ),
            ]),
            CaseItem(Const(sWresp, width: 3), [
              If(
                bFire,
                then: [
                  If.block([
                    Iff(mem.wrespErr, [...countError(), state < sRx]),
                    ElseIf(beatsLeft.eq(0), [state < sRx]),
                    Else([state < sReq]),
                  ]),
                ],
              ),
            ]),
            CaseItem(Const(sRdata, width: 3), [
              If(
                rFire,
                then: [
                  word < word + 1,
                  If(mem.rdataErr, then: [fabErr < 1]),
                  If(
                    mem.rdataLast,
                    then: [
                      If(
                        beatsLeft.eq(0) | fabErr | mem.rdataErr,
                        then: [
                          cplStatus <
                              mux<Logic>(
                                fabErr | mem.rdataErr,
                                Const(statusCa, width: 3),
                                Const(0, width: 3),
                              ),
                          txT < 0,
                          totalDw <
                              mux(
                                fabErr | mem.rdataErr,
                                Const(3, width: 12),
                                cDw.zeroExtend(12) + 3,
                              ),
                          txBase < lane0.zeroExtend(idxW) - 3,
                          state < sTx,
                        ],
                        orElse: [state < sReq],
                      ),
                    ],
                  ),
                ],
              ),
            ]),
            CaseItem(Const(sTx, width: 3), [
              If(
                txFire,
                then: [
                  If(
                    txLast,
                    then: [
                      If(
                        ~cplData | rdStop.eq(rdEnd),
                        then: [state < sRx],
                        orElse: [state < sChunk],
                      ),
                      rdRemaining <
                          rdRemaining -
                              ((rdStop.zeroExtend(13) << 2) - rdStart),
                      rdStart < rdStop.zeroExtend(13) << 2,
                      rdA < rdStop,
                      rdFab < rdFab + (cDw.zeroExtend(aw) << 2),
                      rdFirst < 0,
                    ],
                    orElse: [txT < txT + n, txBase < txBase + n],
                  ),
                ],
              ),
            ]),
          ]),
        ],
      ),
    ]);
  }
}
