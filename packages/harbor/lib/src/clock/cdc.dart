import 'dart:async';

import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../pdk/pdk_provider.dart';
import '../peripherals/bram.dart';
import '../peripherals/sram.dart';
import '../soc/target.dart';
import 'cdc_sram_1rw.dart';

/// A module with flops that hold their value while another clock samples
/// them, with a toggle or a handshake that tells when the value is valid.
///
/// A Vivado build bounds the path from these flops to the sampling clock
/// with `set_max_delay -datapath_only`.
mixin HarborQuasiStatic on Module {
  /// The names of the flops that hold the values.
  List<String> get quasiStaticStems;

  /// The names of the flops of the sampling clock that load the values. The
  /// delay bound ends at the clock of these flops.
  List<String> get quasiStaticSampleStems;

  /// The name of the input with the clock that samples the flops.
  String get quasiStaticClock;
}

/// Clock domain crossing synchronizer.
///
/// Implements a multi-stage flip-flop synchronizer for safely
/// crossing single-bit signals between clock domains. With [width] above 1
/// each bit has its own chain, so during a change the output can have a mix
/// of old and new bits. Use it for bits that are independent of each other,
/// or for values that do not change while the destination uses them.
///
/// For multi-bit data, use [HarborCdcHandshake] or [HarborCdcFifo].
class HarborCdcSync extends BridgeModule {
  /// Number of synchronizer stages (minimum 2).
  final int stages;

  /// Number of bits.
  final int width;

  /// Synchronized output.
  Logic get syncOut => output('sync_out');

  /// With [powerUpValue], a simulation starts each stage at this value, as
  /// an FPGA flop starts at its init value. The SystemVerilog does not
  /// change.
  HarborCdcSync({
    this.stages = 2,
    this.width = 1,
    int? powerUpValue,
    super.name = 'cdc_sync',
  }) : super(
         stages == 2 && width == 1
             ? 'HarborCdcSync'
             : 'HarborCdcSync_S${stages}_W$width',
       ) {
    assert(stages >= 2, 'CDC synchronizer requires at least 2 stages');
    assert(width >= 1, 'CDC synchronizer requires at least 1 bit');

    createPort('async_in', PortDirection.input, width: width);
    createPort('dst_clk', PortDirection.input);
    createPort('dst_reset', PortDirection.input);
    addOutput('sync_out', width: width);

    final dstClk = input('dst_clk');
    final dstReset = input('dst_reset');
    final asyncIn = input('async_in');

    // Chain of flip-flops
    final regs = <Logic>[
      for (var i = 0; i < stages; i++)
        Logic(name: 'sync_stage_$i', width: width),
    ];

    Sequential(dstClk, [
      If(
        dstReset,
        then: [for (final r in regs) r < Const(0, width: width)],
        orElse: [
          regs[0] < asyncIn,
          for (var i = 1; i < stages; i++) regs[i] < regs[i - 1],
        ],
      ),
    ]);

    syncOut <= regs.last;
    if (powerUpValue != null) {
      harborSimPowerUp(dstClk, regs, value: powerUpValue);
    }
  }
}

/// Puts [value] on each of [flops] before a simulation starts, as an FPGA
/// loads its flops at configuration. The SystemVerilog does not change.
///
/// A ROHD flop starts at X, and it drives X when its clock or asynchronous
/// reset changes from X. Until the first valid rising edge of [clk], each X
/// on a flop is replaced with [value].
void harborSimPowerUp(Logic clk, Iterable<Logic> flops, {int value = 0}) {
  final subs = [
    for (final f in flops)
      f.glitch.listen((e) {
        if (!e.newValue.isValid) f.inject(value, fill: true);
      }),
  ];
  for (final f in flops) {
    f.put(value, fill: true);
  }
  var done = false;
  clk.glitch.listen((e) {
    if (done ||
        !e.previousValue.isValid ||
        !LogicValue.isPosedge(e.previousValue, e.newValue)) {
      return;
    }
    done = true;
    unawaited(
      Simulator.postTick.first.then((_) {
        for (final s in subs) {
          s.cancel();
        }
      }),
    );
  });
}

/// Gray code of [b].
Logic harborGray(Logic b) => b ^ (b >>> 1);

/// Binary value of the gray code [g].
Logic harborGrayToBin(Logic g) {
  final bits = List<Logic>.filled(g.width, g[g.width - 1]);
  for (var i = g.width - 2; i >= 0; i--) {
    bits[i] = bits[i + 1] ^ g[i];
  }
  return bits.rconcat();
}

/// Reset for one side of a two-clock bridge.
///
/// It asserts as soon as [own] or [other] asserts, and releases [stages]
/// cycles of [clk] after both are low. Both sides of a bridge thus enter
/// reset together, and each side releases only after it saw both resets low.
///
/// The flops of the chain reset asynchronously and release synchronously, so
/// the result is a flop output in the [clk] domain. A peer pulse of any width
/// that the reset pins of the chain accept resets the full domain for at least
/// [stages] edges of [clk]. [powerUpValue] is as for [HarborCdcSync].
///
/// With [otherSynchronous], [other] is a signal of the [clk] domain. It does
/// not reach the reset pins. It sets every flop of the chain through the data
/// input, so it asserts one edge late and releases [stages] edges after it
/// falls.
Logic harborCdcJoinReset(
  Logic clk,
  Logic own,
  Logic other, {
  int stages = 2,
  int? powerUpValue,
  String name = 'join_reset',
  bool otherSynchronous = false,
}) {
  assert(stages >= 2, 'reset synchronizer needs >= 2 stages');
  final raw = (otherSynchronous ? own : own | other).named('${name}_raw');
  final chain = [
    for (var i = 0; i < stages; i++) Logic(name: '${name}_sync_$i'),
  ];
  Sequential(
    clk,
    [
      if (otherSynchronous) ...[
        chain[0] < other,
        for (var i = 1; i < stages; i++) chain[i] < (chain[i - 1] | other),
      ] else ...[
        chain[0] < Const(0),
        for (var i = 1; i < stages; i++) chain[i] < chain[i - 1],
      ],
    ],
    reset: raw,
    asyncReset: true,
    resetValues: {for (final c in chain) c: Const(1)},
  );
  if (powerUpValue != null) {
    harborSimPowerUp(clk, chain, value: powerUpValue);
  }
  return chain.last.named(name);
}

/// A copy of the join reset [join] that changes only on edges of [clk].
///
/// [join] can assert between edges. Logic that must see one value for each
/// cycle uses this copy, which is [stages] cycles late. The raw [reset] of
/// the [clk] domain holds the copy high.
Logic harborCdcSyncReset(
  Logic clk,
  Logic reset,
  Logic join, {
  int stages = 2,
  String name = 'join_sync',
}) {
  assert(stages >= 2, 'reset synchronizer needs >= 2 stages');
  final chain = [for (var i = 0; i < stages; i++) Logic(name: '${name}_$i')];
  Sequential(
    clk,
    [chain[0] < join, for (var i = 1; i < stages; i++) chain[i] < chain[i - 1]],
    reset: reset,
    resetValues: {for (final c in chain) c: Const(1)},
  );
  return chain.last.named(name);
}

/// Clock domain crossing with handshake protocol.
///
/// Safely transfers multi-bit data between two clock domains
/// using a req/ack handshake.
class HarborCdcHandshake extends BridgeModule {
  /// Data width in bits.
  final int dataWidth;

  HarborCdcHandshake({this.dataWidth = 32, super.name = 'cdc_handshake'})
    : super(
        dataWidth == 32
            ? 'HarborCdcHandshake'
            : 'HarborCdcHandshake_W$dataWidth',
      ) {
    // Source domain
    createPort('src_clk', PortDirection.input);
    createPort('src_reset', PortDirection.input);
    createPort('src_data', PortDirection.input, width: dataWidth);
    createPort('src_valid', PortDirection.input);
    addOutput('src_ready');

    // Destination domain
    createPort('dst_clk', PortDirection.input);
    createPort('dst_reset', PortDirection.input);
    addOutput('dst_data', width: dataWidth);
    addOutput('dst_valid');
    createPort('dst_ready', PortDirection.input);

    final srcClk = input('src_clk');
    final srcReset = input('src_reset');
    final dstClk = input('dst_clk');
    final dstReset = input('dst_reset');

    // Source side: latch data and assert req
    final srcReq = Logic(name: 'src_req');
    final dataReg = Logic(name: 'data_reg', width: dataWidth);

    // The acknowledge register of the destination domain. It is made here,
    // above the source block, because the source block synchronizes it back.
    // A signal with no driver in its place holds X, and the X reaches
    // dataReg through the load condition below, so every bit of the
    // crossing becomes X on the first clock after reset.
    final dstAck = Logic(name: 'dst_ack');

    // Synchronize ack back to src domain
    final ackSync0 = Logic(name: 'ack_sync0');
    final ackSync1 = Logic(name: 'ack_sync1');

    Sequential(srcClk, [
      If(
        srcReset,
        then: [
          srcReq < Const(0),
          dataReg < Const(0, width: dataWidth),
          ackSync0 < Const(0),
          ackSync1 < Const(0),
        ],
        orElse: [
          ackSync0 < dstAck,
          ackSync1 < ackSync0,
          If(
            input('src_valid') & ~srcReq & ~ackSync1,
            then: [dataReg < input('src_data'), srcReq < Const(1)],
          ),
          If(ackSync1, then: [srcReq < Const(0)]),
        ],
      ),
    ]);

    output('src_ready') <= ~srcReq & ~ackSync1;

    // Destination side: synchronize req, latch data, assert ack
    final reqSync0 = Logic(name: 'req_sync0');
    final reqSync1 = Logic(name: 'req_sync1');

    Sequential(dstClk, [
      If(
        dstReset,
        then: [reqSync0 < Const(0), reqSync1 < Const(0), dstAck < Const(0)],
        orElse: [
          reqSync0 < srcReq,
          reqSync1 < reqSync0,
          If(reqSync1 & ~dstAck, then: [dstAck < Const(1)]),
          If(input('dst_ready') & dstAck, then: [dstAck < Const(0)]),
        ],
      ),
    ]);

    output('dst_data') <= dataReg;
    output('dst_valid') <= reqSync1 & dstAck;
  }
}

/// The clock that the single port SRAM macros of a [HarborCdcFifo] run on.
enum HarborCdcSramClock {
  /// The macros run on `wr_clk`.
  write,

  /// The macros run on `rd_clk`.
  read,
}

/// Asynchronous FIFO for clock domain crossing.
///
/// Uses gray-code pointers to safely pass data between two
/// independent clock domains.
class HarborCdcFifo extends BridgeModule {
  /// Data width in bits.
  final int dataWidth;

  /// FIFO depth (must be power of 2).
  final int depth;

  /// Free-space margin (in entries) below which [wr_almost_full] asserts. A
  /// consumer that gates its producer on `~wr_almost_full` can have up to
  /// [almostFullMargin] pushes already in flight (decided but not yet retired)
  /// without overflowing, so this must be >= the producer's worst-case
  /// push-while-deasserting latency. Must be 1.. depth.
  final int almostFullMargin;

  /// Device target. When non-null and [blockRam] is set, the storage array is
  /// backed by target memory instead of flops (see [blockRam]).
  final HarborDeviceTarget? target;

  /// Back the `depth x dataWidth` storage with block RAM where [target] supports
  /// it, instead of a flop array: keeps a deep/wide FIFO off the flop budget.
  /// The gray pointers stay in flops (small).
  ///
  /// On an FPGA target the storage becomes a [HarborDualClockBram], which the
  /// synthesis tool maps onto the cell that `target.blockRam` names (`DP16KD`
  /// on ECP5). On a [HarborAsicTarget] the storage becomes PDK SRAM macros
  /// (see [sramMacro]). The FIFO uses macros with a read port on its own clock
  /// when the PDK has them. Otherwise it uses single port macros on the clock
  /// that [sramClock] names. When [target] is null, or an FPGA or simulation
  /// target has no block RAM, the flop array is used instead and this flag
  /// does nothing. [usesBlockRam] reports which storage the built FIFO has.
  ///
  /// A block RAM read port is SYNCHRONOUS, so the block RAM path adds a
  /// pre-fetch stage that holds the head word in the read port register. The
  /// external contract does not change: `rd_data` is still valid in the SAME
  /// cycle that `rd_empty` is low, and one word for each cycle can still be
  /// read. Only the LATENCY changes. `rd_empty` falls one `rd_clk` cycle later
  /// than with the flop array, because the head word must come out of the RAM
  /// first.
  final bool blockRam;

  /// Whether the storage of this FIFO is block RAM or SRAM macros. False when
  /// [blockRam] is not set, and false when the [target] has no block RAM (or
  /// is null), where the FIFO falls back to the flop array.
  bool get usesBlockRam => _bram != null || sramMacro != null;

  /// The clock of the single port SRAM macros. A [HarborAsicTarget] with
  /// [blockRam] needs it when its PDK has no SRAM macro with a read port,
  /// because a single port macro has one clock pin. The FIFO ignores it on
  /// all other storage.
  ///
  /// With single port macros, the read side counts the pushes through a
  /// synchronizer. When `rd_empty` is low, each counted word comes out on the
  /// next `rd_clk`, so a reader that sets `rd_en` without a look at
  /// `rd_empty` gets no gap. See [blindPopSettleWrCycles] for the time until
  /// a word is surely counted.
  ///
  /// The macros do one read or one write in a clock, and reads go first.
  /// While the reader takes words out of the macros, the flop lanes before
  /// the macros hold the new words, and `wr_full` goes high when they are
  /// full. This continues until the macros are empty, also when the macros
  /// have space.
  ///
  /// With the macros on `wr_clk`, words that wait in the macros come out with
  /// no gap only for `f_rd <= 1.3 * f_wr` when [sramPack] is 2, for
  /// `f_rd <= 1.25 * f_wr` when it is 4, and for `f_rd <= 0.9 * f_wr` when it
  /// is 1. A faster read clock is allowed, but then the promise above holds
  /// only for the counted words that are already in the flop lanes. With the
  /// macros on `rd_clk`, there is no such limit.
  ///
  /// With the macros on `wr_clk`, a pushed word moves from the flop buffer
  /// into the lanes on the next `wr_clk` edge. When words wait in the
  /// macros, `wr_clk` must keep running until the counted words reach the
  /// lane flops. A stopped `wr_clk` can make `rd_empty` go high while a
  /// counted word is still in the macros.
  ///
  /// `wr_almost_full` compares [almostFullMargin] with the words that the
  /// write side has not seen popped, out of [depth]. The macros and the
  /// flop buffers together hold more than [depth] words, so `wr_full` can
  /// stay low when [depth] words are not popped.
  ///
  /// Each side resets the full FIFO, and keeps its users out until the other
  /// side has cleared too. A side that resets while the other clock is
  /// stopped stays blocked until that clock runs.
  final HarborCdcSramClock? sramClock;

  /// When true, a simulation starts the read pointer of the flop storage at
  /// 0 with `rd_empty` high, as the read side reset does. A read side whose
  /// clock is stopped during the reset then gives a valid level to the
  /// write side. The SystemVerilog does not change.
  final bool simReadPowerUp;

  /// The write clock part of the settle time of a pushed word. A word
  /// pushed on a `wr_clk` edge is in the count that the read side uses for
  /// `rd_empty` after [blindPopSettleWrCycles] write clocks plus
  /// [blindPopSettleRdCycles] read clocks, at all clock ratios. `wr_clk`
  /// must run in that time. With the macros on `wr_clk` and words in the
  /// macros, `wr_clk` must also keep running until the counted words reach
  /// the lane flops, see [sramClock]. When `rd_empty` is low after that
  /// time, the reader can pop that word and each word before it on each
  /// `rd_clk` with no look at `rd_empty`. See [sramClock] for the read clock
  /// limit with the macros on `wr_clk`.
  ///
  /// A user block count that tells the reader when to pop does this:
  /// 1. On the write clock, it adds one to the count
  ///    [blindPopSettleWrCycles] write clocks after the last push of a
  ///    block.
  /// 2. It crosses the count as gray code through two read flops. The gray
  ///    value must come from a flop on the write clock.
  /// 3. It adds [blindPopSettleRdCycles] more read flops after these two.
  ///
  /// The two synchronizer flops are not part of [blindPopSettleRdCycles].
  /// They come on top of it.
  ///
  /// The values are the largest of each part over all storage, PDK and
  /// macro clocks. On the flop and read port paths, the write pointer
  /// changes on the push edge and gets to `rd_empty` after 4 read clocks: a
  /// first sample, a late metastable sample, the second synchronizer flop
  /// and the `rd_empty` flop. On the single port path, the count changes
  /// one write clock after the push and is in the count after 5 read clocks:
  /// a first sample, a late metastable sample and three more flops. `rd_empty`
  /// shows it one read clock later, and the two synchronizer flops of the
  /// user count cover that clock.
  static const blindPopSettleWrCycles = 1;

  /// The read clock part of the settle time, see [blindPopSettleWrCycles].
  static const blindPopSettleRdCycles = 5;

  /// The PDK SRAM macro shape of the storage, or null when the storage is not
  /// SRAM macros. [sramMacroCount] macros of this shape tile the storage.
  HarborSramMacroShape? get sramMacro => _sram?.$1;

  /// Entries in one SRAM macro word. It is 1 unless the macros are single
  /// port macros.
  int get sramPack => _sram?.$2 ?? 1;

  /// The number of SRAM macros in the storage, or 0.
  int get sramMacroCount => sramMacro == null
      ? 0
      : _tiles(depth ~/ sramPack, sramMacro!.words) *
            _tiles(dataWidth * sramPack, sramMacro!.width);

  /// The SRAM macro shape and the entries in one macro word.
  final (HarborSramMacroShape, int)? _sram;

  /// The block RAM storage, or null when the FIFO uses the flop array.
  final HarborBlockRam? _bram;

  HarborCdcFifo({
    this.dataWidth = 32,
    this.depth = 8,
    this.almostFullMargin = 1,
    this.target,
    this.blockRam = false,
    this.sramClock,
    this.simReadPowerUp = false,
    super.name = 'cdc_fifo',
    // Derive the module definition name from the parameters so that two
    // differently-sized FIFOs (e.g. a Wishbone-CDC bridge's request and
    // response paths) do not collide on one reserved definitionName in ROHD.
  }) : _bram = blockRam ? target?.blockRam : null,
       _sram = blockRam && target is HarborAsicTarget
           ? _pickSramMacro(target.provider, depth, dataWidth, sramClock)
           : null,
       // Two FIFOs of one size but a different storage have a different
       // structure, so the block RAM one takes its own definition name and the
       // two cannot dedupe onto one definition.
       super(
         'HarborCdcFifo_${dataWidth}w${depth}d'
         '${blockRam && target?.blockRam != null ? '_bram' : ''}'
         '${blockRam && target is HarborAsicTarget ? '_sram' : ''}'
         '${singlePortSram(blockRam: blockRam, target: target) ? _singlePortName(target! as HarborAsicTarget, sramClock!, almostFullMargin) : ''}',
       ) {
    assert(
      depth >= 2 && (depth & (depth - 1)) == 0,
      'HarborCdcFifo depth must be a power of 2 and >= 2',
    );
    assert(
      almostFullMargin >= 1 && almostFullMargin <= depth,
      'almostFullMargin must be in 1..depth',
    );

    // Write domain
    createPort('wr_clk', PortDirection.input);
    createPort('wr_reset', PortDirection.input);
    createPort('wr_data', PortDirection.input, width: dataWidth);
    createPort('wr_en', PortDirection.input);
    addOutput('wr_full');
    // Asserted (write domain) when the FIFO has fewer than [almostFullMargin]
    // free entries left. Conservative: it uses the SYNCHRONIZED read pointer,
    // so it can only ever OVER-estimate occupancy (the real read side may have
    // advanced further than the write domain has yet observed), never
    // under-estimate it, which is exactly the safe direction for back-pressure.
    addOutput('wr_almost_full');

    // Read domain
    createPort('rd_clk', PortDirection.input);
    createPort('rd_reset', PortDirection.input);
    addOutput('rd_data', width: dataWidth);
    createPort('rd_en', PortDirection.input);
    addOutput('rd_empty');

    if (singlePortSram(blockRam: blockRam, target: target)) {
      HarborCdcSram1rw.build(
        this,
        pdk: (target! as HarborAsicTarget).provider,
        shape: sramMacro!,
        pack: sramPack,
        macroOnWrite: sramClock == HarborCdcSramClock.write,
      );
      return;
    }

    // Pointer width includes extra bit for full/empty detection
    final ptrWidth = _log2(depth) + 1;

    final wrPtr = Logic(name: 'wr_ptr', width: ptrWidth);
    final wrPtrGray = Logic(name: 'wr_ptr_gray', width: ptrWidth);
    final rdPtrGraySync = Logic(name: 'rd_ptr_gray_sync', width: ptrWidth);

    final rdPtr = Logic(name: 'rd_ptr', width: ptrWidth);
    final rdPtrGray = Logic(name: 'rd_ptr_gray', width: ptrWidth);
    final wrPtrGraySync = Logic(name: 'wr_ptr_gray_sync', width: ptrWidth);

    Logic gray(Logic b) => b ^ (b >>> 1);

    // Each gray pointer is a flop of its own. The other domain samples it at any
    // time, so it must change one bit for each step. A gray code made from the
    // binary flops can glitch through codes that are more steps away.
    final wrFull = Logic(name: 'wr_full_reg');
    final wrPush = (input('wr_en') & ~wrFull).named('wr_push');
    final wrPtrNext = mux(wrPush, wrPtr + 1, wrPtr).named('wr_ptr_next');
    final wrGrayNext = gray(wrPtrNext).named('wr_ptr_gray_next');
    // Full: the next write gray equals the read gray with the top 2 bits
    // inverted. The flag is a flop, so it can only be late, never early.
    final wrFullNext = wrGrayNext
        .eq(
          [
            ~rdPtrGraySync.getRange(ptrWidth - 2, ptrWidth),
            rdPtrGraySync.getRange(0, ptrWidth - 2),
          ].concat(),
        )
        .named('wr_full_next');
    output('wr_full') <= wrFull;

    // Almost-full (write domain): convert the synchronized read gray pointer
    // back to binary, compute the occupancy as the modulo-2*depth difference of
    // the binary write and read pointers, and assert when free space has fallen
    // below [almostFullMargin]. Using the SYNCHRONIZED (lagging) read pointer
    // only ever makes occupancy look LARGER than it truly is, so this signal is
    // conservatively safe for back-pressure (it never under-reports fullness).
    //
    // Gray->binary: bin[msb] = gray[msb], bin[i] = bin[i+1] ^ gray[i].
    final rdBinBits = List<Logic?>.filled(ptrWidth, null);
    rdBinBits[ptrWidth - 1] = rdPtrGraySync.slice(ptrWidth - 1, ptrWidth - 1);
    for (var i = ptrWidth - 2; i >= 0; i--) {
      rdBinBits[i] = rdBinBits[i + 1]! ^ rdPtrGraySync.slice(i, i);
    }
    final rdPtrBinSync = rdBinBits.reversed
        .map((b) => b!)
        .toList()
        .concat()
        .named('rd_ptr_bin_sync');
    // Occupancy modulo 2*depth (ptrWidth bits wrap correctly under subtraction).
    final occupancy = (wrPtr - rdPtrBinSync).named('fifo_occupancy');
    // free < margin  <=>  occupancy > depth - margin. The registered full flag
    // can stay high one cycle after the occupancy falls, so it is included and
    // full always implies almost full.
    output('wr_almost_full') <=
        occupancy.gt(Const(depth - almostFullMargin, width: ptrWidth)) | wrFull;

    // Write domain logic
    final wrClk = input('wr_clk');
    final wrReset = input('wr_reset');

    // Storage memory: `depth` entries of `dataWidth` bits. Written in the write
    // domain at the low (non-wrap) bits of the write pointer, read in the read
    // domain at the low bits of a read-side pointer. The extra wrap bit of the
    // pointers (used only for full/empty detection) is dropped here.
    //
    // Flop storage keeps the array here and reads it combinational. Block RAM
    // storage puts the array in a [HarborDualClockBram] instead, and its read
    // port is SYNCHRONOUS (see the pre-fetch stage in the read domain below).
    final addrWidth = ptrWidth - 1;
    final mem = usesBlockRam
        ? const <Logic>[]
        : <Logic>[
            for (var i = 0; i < depth; i++)
              Logic(name: 'mem_$i', width: dataWidth),
          ];
    final wrAddr = wrPtr.getRange(0, addrWidth);

    // Synchronize read pointer gray to write domain
    final rdGraySync0 = Logic(name: 'rd_gray_sync0', width: ptrWidth);
    Sequential(wrClk, [
      If(
        wrReset,
        then: [
          wrPtr < Const(0, width: ptrWidth),
          wrPtrGray < Const(0, width: ptrWidth),
          wrFull < Const(0),
          rdGraySync0 < Const(0, width: ptrWidth),
          rdPtrGraySync < Const(0, width: ptrWidth),
        ],
        orElse: [
          rdGraySync0 < rdPtrGray,
          rdPtrGraySync < rdGraySync0,
          wrPtr < wrPtrNext,
          wrPtrGray < wrGrayNext,
          wrFull < wrFullNext,
        ],
      ),
    ]);
    // The storage has no reset, the same as the block RAM write port. A word
    // written during the reset is at an address that the pointers count only
    // after a push writes that address again.
    if (!usesBlockRam) {
      Sequential(wrClk, [
        If(
          wrPush,
          then: [
            for (var i = 0; i < depth; i++)
              If(wrAddr.eq(i), then: [mem[i] < input('wr_data')]),
          ],
        ),
      ]);
    }

    // Read domain logic
    final rdClk = input('rd_clk');
    final rdReset = input('rd_reset');

    final wrGraySync0 = Logic(name: 'wr_gray_sync0', width: ptrWidth);

    if (!usesBlockRam) {
      final rdEmpty = Logic(name: 'rd_empty_reg');
      if (simReadPowerUp) {
        harborSimPowerUp(input('rd_clk'), [rdPtr, rdPtrGray]);
        harborSimPowerUp(input('rd_clk'), [rdEmpty], value: 1);
      }
      final rdPop = (input('rd_en') & ~rdEmpty).named('rd_pop');
      final rdPtrNext = mux(rdPop, rdPtr + 1, rdPtr).named('rd_ptr_next');
      final rdGrayNext = gray(rdPtrNext).named('rd_ptr_gray_next');
      Sequential(rdClk, [
        If(
          rdReset,
          then: [
            rdPtr < Const(0, width: ptrWidth),
            rdPtrGray < Const(0, width: ptrWidth),
            rdEmpty < Const(1),
            wrGraySync0 < Const(0, width: ptrWidth),
            wrPtrGraySync < Const(0, width: ptrWidth),
          ],
          orElse: [
            wrGraySync0 < wrPtrGray,
            wrPtrGraySync < wrGraySync0,
            rdPtr < rdPtrNext,
            rdPtrGray < rdGrayNext,
            // Empty is a flop like full, so it can only be late, never early.
            rdEmpty < rdGrayNext.eq(wrPtrGraySync),
          ],
        ),
      ]);
      output('rd_empty') <= rdEmpty;

      // Combinational read: mux the addressed memory entry onto rd_data using
      // the low (non-wrap) bits of the read pointer.
      final rdAddr = rdPtr.getRange(0, addrWidth);
      Combinational([
        Case(
          rdAddr,
          [
            for (var i = 0; i < depth; i++)
              CaseItem(Const(i, width: addrWidth), [
                output('rd_data') < mem[i],
              ]),
          ],
          defaultItem: [output('rd_data') < Const(0, width: dataWidth)],
        ),
      ]);
      return;
    }

    // Block RAM storage. The read port of a block RAM is SYNCHRONOUS: the data
    // of an address comes out one `rd_clk` cycle later. To keep the same
    // external contract as the flop array (`rd_data` valid in the SAME cycle
    // that `rd_empty` is low), the read side PRE-FETCHES the head word into the
    // read port register, where it waits for the consumer.
    //
    // Two pointers do this:
    //   * `fetchPtr` says which entry to read OUT OF the RAM next. It runs one
    //     entry ahead while the head word waits in the register.
    //   * `rdPtr` says which entries the consumer has TAKEN. It is the pointer
    //     that crosses to the write domain, so an entry stays reserved until
    //     the consumer has the word. The write side therefore cannot overwrite
    //     the pre-fetched entry, and the depth of the FIFO does not change.
    //
    // `dataValid` follows the read port register: a fetch of cycle N puts both
    // its data and `dataValid` in place in cycle N+1, so the two never
    // disagree and no half-fetched word is observable. The register HOLDS while
    // no fetch goes out (the read enable of the port is low), so `rd_data` also
    // cannot change under a consumer that does not read.
    final fetchPtr = Logic(name: 'fetch_ptr', width: ptrWidth);
    final fetchPtrGray = gray(fetchPtr).named('fetch_ptr_gray');
    // No entry left to pre-fetch: the same gray comparison as `rd_empty` of the
    // flop path, but against the pointer of the pre-fetch instead.
    final memEmpty = fetchPtrGray.eq(wrPtrGraySync).named('mem_empty');
    final dataValid = Logic(name: 'rd_data_valid');
    // A word leaves the FIFO. This is `rd_en & ~rd_empty`, written from
    // `dataValid` because `rd_empty` is driven from it below.
    final pop = (input('rd_en') & dataValid).named('rd_pop');
    // Send a fetch only when the read port register is free in the next cycle:
    // it either holds nothing, or the consumer takes what it holds now. So one
    // fetch at most is ever in flight and no pre-fetched word is lost.
    final fetch = (~memEmpty & (~dataValid | pop)).named('rd_fetch');

    final rdWord = _bram != null
        ? HarborDualClockBram(
            wrClk: wrClk,
            wrEn: wrPush,
            wrAddr: wrAddr,
            wrData: input('wr_data'),
            rdClk: rdClk,
            rdReset: rdReset,
            rdEn: fetch,
            rdAddr: fetchPtr.getRange(0, addrWidth),
            width: dataWidth,
            depth: depth,
            primitive: _bram,
            name: 'storage',
          ).rdData
        : _buildSramMacros(
            (target! as HarborAsicTarget).provider,
            wrClk: wrClk,
            wrPush: wrPush,
            wrAddr: wrAddr,
            rdClk: rdClk,
            rdReset: rdReset,
            fetch: fetch,
            fetchAddr: fetchPtr.getRange(0, addrWidth),
          );

    Sequential(rdClk, [
      If(
        rdReset,
        then: [
          rdPtr < Const(0, width: ptrWidth),
          rdPtrGray < Const(0, width: ptrWidth),
          wrGraySync0 < Const(0, width: ptrWidth),
          wrPtrGraySync < Const(0, width: ptrWidth),
          fetchPtr < Const(0, width: ptrWidth),
          dataValid < Const(0),
        ],
        orElse: [
          wrGraySync0 < wrPtrGray,
          wrPtrGraySync < wrGraySync0,
          If(pop, then: [rdPtr < rdPtr + 1, rdPtrGray < gray(rdPtr + 1)]),
          If(fetch, then: [fetchPtr < fetchPtr + 1]),
          // A fetch of this cycle lands in the read port register at the next
          // edge, which is the same edge that sets `dataValid`.
          If(
            fetch,
            then: [dataValid < Const(1)],
            orElse: [
              If(pop, then: [dataValid < Const(0)]),
            ],
          ),
        ],
      ),
    ]);

    output('rd_data') <= rdWord;
    output('rd_empty') <= ~dataValid;
  }

  static int _tiles(int size, int tile) => (size + tile - 1) ~/ tile;

  /// Whether a FIFO with [blockRam] on [target] has single port SRAM macros
  /// for storage, and thus uses [sramClock].
  static bool singlePortSram({
    required bool blockRam,
    HarborDeviceTarget? target,
  }) =>
      blockRam &&
      target is HarborAsicTarget &&
      !target.provider.sramMacroShapes.any((s) => s.readPort) &&
      target.provider.hasSramMacro &&
      target.provider.sramMacroShapes.isNotEmpty;

  /// The lane depths change with the margin, so the name has it and the PDK.
  static String _singlePortName(
    HarborAsicTarget target,
    HarborCdcSramClock clock,
    int margin,
  ) =>
      '_1rw_${clock.name}_m${margin}_'
      '${target.provider.sramLibName ?? target.provider.sramMacroCells.first}';

  /// The macro shape that tiles `depth x width` with the fewest macros, then
  /// the fewest unused bits, and the entries in one macro word.
  ///
  /// Read port macros keep one entry in a word. Single port macros keep the
  /// most entries in a word (1, 2 or 4) that do not make more macros.
  static (HarborSramMacroShape, int) _pickSramMacro(
    PdkProvider pdk,
    int depth,
    int width,
    HarborCdcSramClock? clock,
  ) {
    final all = pdk.hasSramMacro
        ? pdk.sramMacroShapes
        : const <HarborSramMacroShape>[];
    if (all.isEmpty) {
      throw ArgumentError(
        'HarborCdcFifo of depth $depth and width $width with blockRam needs '
        'an SRAM macro, and the ${pdk.name} PDK has none.',
      );
    }
    final readPort = all.where((s) => s.readPort).toList();
    if (readPort.isEmpty && clock == null) {
      throw ArgumentError(
        'HarborCdcFifo of depth $depth and width $width with blockRam on the '
        '${pdk.name} PDK needs sramClock. Its SRAM macros '
        '(${all.join(', ')}) have no read port on its own clock, and a 1rw '
        'macro has one clock pin, so sramClock must name the clock that the '
        'macros run on. A Harbor module that has this FIFO inside passes the '
        'value from its own sramClock option.',
      );
    }
    (HarborSramMacroShape, int, int) best(
      Iterable<HarborSramMacroShape> shapes,
      int words,
      int bits,
    ) {
      int count(HarborSramMacroShape s) =>
          _tiles(words, s.words) * _tiles(bits, s.width);
      int waste(HarborSramMacroShape s) =>
          count(s) * s.words * s.width - words * bits;
      final s = shapes.reduce((a, b) {
        final byCount = count(a).compareTo(count(b));
        if (byCount != 0) return byCount < 0 ? a : b;
        return waste(a) <= waste(b) ? a : b;
      });
      return (s, count(s), waste(s));
    }

    if (readPort.isNotEmpty) {
      return (best(readPort, depth, width).$1, 1);
    }
    final base = best(all, depth, width);
    var pick = (base.$1, 1);
    for (final k in const [2, 4]) {
      if (depth ~/ k < 2) break;
      final packed = best(all, depth ~/ k, width * k);
      if (packed.$2 <= base.$2) pick = (packed.$1, k);
    }
    return pick;
  }

  /// Builds the storage from [sramMacro] tiles and returns the head word.
  ///
  /// The write port writes on `wr_clk` and the read port reads on `rd_clk`.
  /// Each entry has its own macro address, because a read and a write of one
  /// address in the same cycle give undefined data. A macro drives X after a
  /// clock edge with no read, so a register keeps the word of the last fetch.
  Logic _buildSramMacros(
    PdkProvider pdk, {
    required Logic wrClk,
    required Logic wrPush,
    required Logic wrAddr,
    required Logic rdClk,
    required Logic rdReset,
    required Logic fetch,
    required Logic fetchAddr,
  }) {
    final shape = sramMacro!;
    final macro = pdk.sramMacro(words: shape.words, width: shape.width)!;
    String pin(String name) => macro.pinMapping[name] ?? name;
    final macroAddrWidth = (shape.words - 1).bitLength;
    final rows = _tiles(depth, shape.words);
    final cols = _tiles(dataWidth, shape.width);
    final rowBits = rows > 1 ? (rows - 1).bitLength : 0;
    Logic local(Logic a) => a.width >= macroAddrWidth
        ? a.getRange(0, macroAddrWidth)
        : a.zeroExtend(macroAddrWidth);
    Logic row(Logic a) => a.getRange(macroAddrWidth, macroAddrWidth + rowBits);
    final wrData = input('wr_data').zeroExtend(cols * shape.width);
    final maskBits =
        shape.width ~/ (macro.params['writeMaskBits'] ?? shape.width);

    final rowData = <Logic>[];
    for (var r = 0; r < rows; r++) {
      final wrSel = rowBits == 0 ? wrPush : wrPush & row(wrAddr).eq(r);
      final rdSel = rowBits == 0 ? fetch : fetch & row(fetchAddr).eq(r);
      final slices = <Logic>[];
      for (var c = 0; c < cols; c++) {
        final m = addSubModule(
          HarborPdkSramMacro(
            macro: macro,
            addrWidth: macroAddrWidth,
            dataWidth: shape.width,
            name: 'storage_${r}_$c',
          ),
        );
        void drive(String name, Logic value) =>
            m.input(pin(name)).srcConnection! <= value;
        drive('clk', wrClk);
        drive('addr', local(wrAddr));
        drive(
          'dataIn',
          wrData.getRange(c * shape.width, (c + 1) * shape.width),
        );
        drive('chipSelect', macro.level('chipSelect', wrSel));
        drive('writeEnable', macro.level('writeEnable', Const(1)));
        if (macro.pinMapping.containsKey('writeMask')) {
          drive(
            'writeMask',
            macro.level('writeMask', Const(1, width: maskBits, fill: true)),
          );
        }
        drive('clk1', rdClk);
        drive('addr1', local(fetchAddr));
        drive('chipSelect1', macro.level('chipSelect1', rdSel));
        slices.add(m.output(pin('dataOut1')));
      }
      rowData.add(slices.rconcat().getRange(0, dataWidth));
    }

    // The row of a fetch, the fetch flag and the kept word all change on the
    // edge after the fetch, when the macro data comes out.
    final fetched = Logic(name: 'sram_fetched');
    final fetchedRow = rowBits == 0
        ? null
        : Logic(name: 'sram_fetched_row', width: rowBits);
    final held = Logic(name: 'sram_held', width: dataWidth);
    var port = rowData.first;
    for (var r = 1; r < rows; r++) {
      port = mux(fetchedRow!.eq(r), rowData[r], port);
    }
    port = port.named('sram_port_data');
    Sequential(rdClk, [
      If(
        rdReset,
        then: [
          fetched < Const(0),
          if (fetchedRow != null) fetchedRow < Const(0, width: rowBits),
          held < Const(0, width: dataWidth),
        ],
        orElse: [
          fetched < fetch,
          if (fetchedRow != null)
            If(fetch, then: [fetchedRow < row(fetchAddr)]),
          If(fetched, then: [held < port]),
        ],
      ),
    ]);
    return mux(fetched, port, held).named('sram_rd_data');
  }

  static int _log2(int val) {
    var result = 0;
    var v = val;
    while (v > 1) {
      v >>= 1;
      result++;
    }
    return result;
  }
}

/// Makes a flop on [clk] that loads [d] and sets at once on [set], under
/// [name]. A vendor flop keeps synthesis from merging two copies.
typedef HarborResetCopy =
    Logic Function(Logic clk, Logic d, Logic set, String name);

final _syncFlops = Expando<bool>('harborSyncFlop');

/// Marks [flop] as a stage of a synchronizer, and gives it back. A Vivado
/// build puts ASYNC_REG on a marked flop, and bounds the path into the first
/// stage of the chain.
Logic harborMarkSync(Logic flop) {
  _syncFlops[flop] = true;
  return flop;
}

/// Whether [flop] has a [harborMarkSync] mark.
bool harborIsSyncFlop(Logic flop) => _syncFlops[flop] ?? false;

/// Gives [irq] from one flop on [clk] when [cross] is true, else [irq]. A
/// device on its own clock drives its `interrupt` through this flop, so a
/// synchronizer on another clock samples a flop and no logic. The flop adds
/// 1 [clk] cycle.
Logic harborInterruptFlop(
  Logic clk,
  Logic reset,
  Logic irq, {
  required bool cross,
}) {
  if (!cross) return irq;
  final q = Logic(name: 'interrupt_q');
  Sequential(clk, reset: reset, [q < irq]);
  return q;
}

/// Whether a flop drives [s], through wires only.
bool harborFromFlop(Logic s) {
  for (Logic? x = s; x != null; x = x.srcConnection) {
    if (x.isOutput && x.parentModule is Sequential) return true;
  }
  return false;
}
