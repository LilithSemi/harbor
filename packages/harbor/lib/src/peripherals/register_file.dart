import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../blackbox/ecp5/ecp5.dart';
import '../blackbox/ice40/ice40.dart';
import '../blackbox/ram_sim_group.dart';
import '../blackbox/xilinx/xilinx.dart';
import '../soc/target.dart';
import 'bram.dart';
import 'xilinx_bram_plan.dart';

/// What a read of an entry gives when a write to the same entry occurs on
/// the same clock edge.
enum HarborReadDuringWrite {
  /// The read gives the new data.
  writeFirst,

  /// The read gives the old data.
  readFirst,

  /// The read data is not defined. Simulation gives X in the whole read word
  /// (UG473 table 1-4), whatever bytes the write changes, so a test fails if
  /// the design uses that data. A write with no strobe bit set is no write.
  dontCare,
}

/// A configurable multi-read / multi-write register file.
///
/// The default shape is 2-read / 1-write, which maps directly onto a single
/// storage primitive (an iCE40 EBR on FPGA, a flop array in simulation) and is
/// what the FP and vector register files use. Dual-issue cores raise
/// [numReadPorts] (one rs1+rs2 pair per dispatched instruction) and
/// [numWritePorts] (one per committed instruction).
///
/// A real single-write-port storage primitive (block RAM, compiled macro)
/// cannot accept two writes in the same cycle. To get multi-write behaviour
/// the file is split into [numBanks] banks selected by the low bits of the
/// register index. Writes to distinct banks proceed in parallel. Two writes
/// that collide on the same bank are arbitrated: the older (lower-indexed)
/// write port is serviced and the younger is back-pressured via its
/// `wr*_ready` output, the consumer (e.g. the OoO commit stage) must hold that
/// write and retry next cycle. A write-after-write to the *same* register in
/// the same cycle is special-cased: the youngest writer's value wins and both
/// ports report ready. (A configurable per-bank write buffer to absorb
/// conflicts without stalling is planned via [writeBufferDepth]. Depth 0, the
/// default, is the pure stall-on-conflict arbiter.)
///
/// Because the banking/arbitration logic is the same RTL across backends, a
/// simulation faithfully models the FPGA/ASIC conflict stalls.
///
/// By default ([reservedZero] == true) the file follows RISC-V x0 semantics:
/// reads of entry 0 always return zero and writes to entry 0 are dropped (the
/// caller need not suppress them, though it typically does). Set
/// [reservedZero] to false to make entry 0 a normal storage entry, reads return
/// its stored value and writes to it take effect like any other entry. This
/// lets the file be used as a generic byte buffer where entry 0 must hold real
/// data.
///
/// [readDuringWrite] sets what a read of an entry gives in the same cycle as
/// an accepted write to that entry. The default, write-first, gives the new
/// data and costs bypass flops on block RAM. Read-first and don't-care use
/// the native mode of the block and add no bypass. A read of a different
/// entry is not affected by the write. The read data then shows
/// [readLatency] cycles after the address. A write during reset is
/// dropped on every backend, and its `wr_ready` (or `wr{w}_ready`) output
/// reads 0 during reset on every backend too, so a caller counting accepted
/// writes does not count the drop. Reset clears the entries only on the flop
/// backends with [resetEntries]. Block RAM keeps its contents through reset.
///
/// Block RAM read latency is ECP5 1 or 2, Xilinx 1, and iCE40 0.
/// ECP5 latency 2 enables its output register. Other values are errors.
///
/// Port names preserve backwards compatibility: with a single write port the
/// ports are `wr_en`/`wr_addr`/`wr_data` (plus a `wr_ready` that is asserted
/// except during reset). With multiple write ports they are `wr{w}_en`/`wr{w}_addr`/
/// `wr{w}_data`/`wr{w}_ready`. Read ports are always `rd{r}_addr`/`rd{r}_data`.
class HarborRegisterFile extends BridgeModule {
  final int numEntries;
  final int dataWidth;
  final int addrWidth;
  final int numReadPorts;
  final int numWritePorts;
  final int numBanks;
  final int writeBufferDepth;

  /// When true (the default), entry 0 follows RISC-V x0 semantics: reads of
  /// entry 0 always return zero and writes to entry 0 are dropped. When false,
  /// entry 0 is a normal storage entry that round-trips written values like any
  /// other entry.
  final bool reservedZero;

  /// When true (the default), reset clears the entries of the flop backends.
  /// When false, the flop entries take no reset and read X until written, as
  /// block RAM does. Use false when the caller never reads an entry it did not
  /// write, so the reset does not fan out to every entry flop.
  final bool resetEntries;

  /// Adds a `wr_strb` input with one bit for each byte of the word. A write
  /// changes only the bytes whose bit is set. It needs one write port, one
  /// bank and a [dataWidth] that is a multiple of 8. Files without it keep
  /// their layout.
  final bool byteWrite;

  /// Read latency in cycles: 0 = combinational/mid-cycle read (flop array,
  /// iCE40 negedge EBR), 1 = registered full-cycle read (ECP5 posedge EBR). A
  /// non-zero latency keeps the read off the combinational ALU path (timing)
  /// at the cost of one extra cycle. The consumer must align its read handshake
  /// (done/valid) to it. The flop model honours this latency too, so the +1
  /// read pipeline is simulatable without the EBR blackbox.
  final int readLatency;

  /// What a read gives when a write to the same entry occurs in the same
  /// cycle. ECP5 refuses [HarborReadDuringWrite.readFirst], because the
  /// DP16KD does not define the read of one port when the other port writes
  /// the same address on the same edge.
  final HarborReadDuringWrite readDuringWrite;

  /// Number of address bits that select the bank (low bits of the register
  /// index). Zero when there is a single bank.
  int get _bankBits => numBanks <= 1 ? 0 : (numBanks - 1).bitLength;

  Logic readData(int r) => output('rd${r}_data');

  /// Back-compat getters for the default 2-read shape.
  Logic get rd0Data => output('rd0_data');
  Logic get rd1Data => output('rd1_data');

  /// Ready (write-accepted) output for write port [w]. With a single write
  /// port this is `wr_ready`, asserted except during reset.
  Logic writeReady(int w) => output(_wrName(w, 'ready'));

  String _wrName(int w, String suffix) =>
      numWritePorts == 1 ? 'wr_$suffix' : 'wr${w}_$suffix';

  /// Flop storage, present only in the simulation/non-BRAM model. A flat array
  /// of [numEntries]. Banking constrains only the write arbiter, not the
  /// physical layout (flops are naturally multi-read/multi-write).
  List<Logic>? _storage;

  /// Byte strobe of the write port, or null without [byteWrite].
  Logic? _wrStrb;

  /// Write enable of byte [lane] of a block: [en] alone without [byteWrite].
  Logic _laneWrite(Logic en, int lane) =>
      _wrStrb == null || lane >= _wrStrb!.width ? en : en & _wrStrb![lane];

  /// Testbench hook to read an entry's value (simulation model only).
  LogicValue? getData(LogicValue addr) => _storage?[addr.toInt()].value;

  /// Read latency implied by the backend the given config selects.
  ///
  /// iCE40 uses a negedge-read EBR that completes mid-cycle (latency 0). ECP5
  /// DP16KD and the Xilinx block RAM path are posedge-registered (latency 1).
  /// The Xilinx BRAM path is only used for the single-write, single-bank shape.
  /// Any other Xilinx config falls to the flop backend, which stays at latency
  /// 0 (the buffered multi-write path requires it).
  static int _defaultReadLatency(
    HarborDeviceTarget? target,
    int numWritePorts,
    int numBanks,
  ) =>
      blockRamReadLatency(
        target,
        numWritePorts: numWritePorts,
        numBanks: numBanks,
      ) ??
      0;

  /// Read latency of the block RAM that [target] selects for this shape, or
  /// null when the shape uses flops. ECP5 also supports latency 2 with its
  /// output register enabled. Other block RAM backends require this latency.
  static int? blockRamReadLatency(
    HarborDeviceTarget? target, {
    int numWritePorts = 1,
    int numBanks = 1,
  }) {
    if (target is! HarborFpgaTarget) return null;
    switch (target.vendor) {
      case HarborFpgaVendor.ice40:
        return 0;
      case HarborFpgaVendor.ecp5:
        return 1;
      case HarborFpgaVendor.cyclone4:
      case HarborFpgaVendor.vivado:
      case HarborFpgaVendor.openXc7:
        return (numWritePorts == 1 && numBanks == 1) ? 1 : null;
    }
  }

  /// The SystemVerilog module name. It carries every parameter that alters the
  /// generated body so structurally-distinct files stay distinct.
  static String _definitionName({
    required int numEntries,
    required int dataWidth,
    required int numReadPorts,
    required int numWritePorts,
    required int numBanks,
    required int readLatency,
    required int writeBufferDepth,
    required bool reservedZero,
    required String backend,
    required bool byteWrite,
    required bool resetEntries,
    required HarborReadDuringWrite readDuringWrite,
  }) =>
      'HarborRegisterFile_E${numEntries}_W${dataWidth}_'
      'R${numReadPorts}_W${numWritePorts}_B${numBanks}_'
      'L${readLatency}_BUF${writeBufferDepth}_Z${reservedZero ? 1 : 0}_'
      '$backend${byteWrite ? '_BW' : ''}${resetEntries ? '' : '_NR'}'
      '${switch (readDuringWrite) {
        HarborReadDuringWrite.writeFirst => '',
        HarborReadDuringWrite.readFirst => '_RDF',
        HarborReadDuringWrite.dontCare => '_RDX',
      }}';

  /// Name of the storage backend that [target] selects for this shape.
  static String _backendName(
    HarborDeviceTarget? target,
    int numEntries,
    int numWritePorts,
    int numBanks,
    int dataWidth,
    bool byteWrite,
  ) {
    if (target is! HarborFpgaTarget) return 'flop';
    switch (target.vendor) {
      case HarborFpgaVendor.ice40:
        return 'ice40';
      case HarborFpgaVendor.ecp5:
        return 'ecp5';
      case HarborFpgaVendor.cyclone4:
        return numWritePorts == 1 && numBanks == 1 ? 'm9k' : 'flop';
      case HarborFpgaVendor.vivado:
      case HarborFpgaVendor.openXc7:
        if (numWritePorts != 1 || numBanks != 1) return 'flop';
        final shape = xilinxBramPlan(
          depth: numEntries,
          width: dataWidth,
          byteWrite: byteWrite && dataWidth % 8 == 0,
        ).shape;
        // The shapes from before the chooser keep their names, so their
        // SystemVerilog does not change.
        return switch ((shape.cell, shape.portWidth)) {
          (XilinxBramCell.ramb36, 36) => 'xilinx',
          (XilinxBramCell.ramb36, 72 || 18) => 'xilinxSdp72',
          (XilinxBramCell.ramb36, final w) => 'xilinxB36x$w',
          (XilinxBramCell.ramb18, final w) => 'xilinxB18x$w',
        };
    }
  }

  HarborRegisterFile({
    this.numEntries = 32,
    this.dataWidth = 32,
    this.numReadPorts = 2,
    this.numWritePorts = 1,
    this.numBanks = 1,
    this.writeBufferDepth = 0,
    this.reservedZero = true,
    this.byteWrite = false,
    this.resetEntries = true,
    this.readDuringWrite = HarborReadDuringWrite.writeFirst,
    HarborDeviceTarget? target,
    int? forceReadLatency,
    String? name,
  }) : addrWidth = numEntries > 1 ? (numEntries - 1).bitLength : 1,
       readLatency =
           forceReadLatency ??
           _defaultReadLatency(target, numWritePorts, numBanks),
       super(
         // The definition name must encode every parameter that changes the
         // generated body, so two structurally-different register files never
         // collide onto one reserved module name (the ROHD uniquifier throws on
         // a reserved-name clash). E/W/R/W/B alone is not enough: read latency
         // (the +1 read-pipeline stage), the write buffer, and the x0-zero
         // semantics all rewrite the body. A Full core hits this: its integer
         // file (Xilinx BRAM, latency 1, x0=zero) and FP file (flop, latency 0,
         // no zero register) share E32_W64_R2_W1_B1.
         _definitionName(
           numEntries: numEntries,
           dataWidth: dataWidth,
           numReadPorts: numReadPorts,
           numWritePorts: numWritePorts,
           numBanks: numBanks,
           readLatency:
               forceReadLatency ??
               _defaultReadLatency(target, numWritePorts, numBanks),
           writeBufferDepth: writeBufferDepth,
           reservedZero: reservedZero,
           backend: _backendName(
             target,
             numEntries,
             numWritePorts,
             numBanks,
             dataWidth,
             byteWrite,
           ),
           byteWrite: byteWrite,
           resetEntries: resetEntries,
           readDuringWrite: readDuringWrite,
         ),
         name: name ?? 'regfile',
       ) {
    if (numReadPorts < 1) {
      throw ArgumentError('numReadPorts must be >= 1 (got $numReadPorts).');
    }
    if (numWritePorts < 1) {
      throw ArgumentError('numWritePorts must be >= 1 (got $numWritePorts).');
    }
    if (numBanks < 1 || (numBanks & (numBanks - 1)) != 0) {
      throw ArgumentError('numBanks must be a power of two (got $numBanks).');
    }
    if (numEntries % numBanks != 0) {
      throw ArgumentError(
        'numEntries ($numEntries) must be divisible by numBanks ($numBanks).',
      );
    }
    if (byteWrite &&
        (numWritePorts != 1 || numBanks != 1 || dataWidth % 8 != 0)) {
      throw ArgumentError(
        'byteWrite needs one write port, one bank and whole bytes '
        '(got numWritePorts=$numWritePorts, numBanks=$numBanks, '
        'dataWidth=$dataWidth).',
      );
    }
    if (writeBufferDepth < 0) {
      throw ArgumentError(
        'writeBufferDepth must be >= 0 (got $writeBufferDepth).',
      );
    }

    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    for (var r = 0; r < numReadPorts; r++) {
      createPort('rd${r}_addr', PortDirection.input, width: addrWidth);
      createPort('rd${r}_data', PortDirection.output, width: dataWidth);
    }
    for (var w = 0; w < numWritePorts; w++) {
      createPort(_wrName(w, 'en'), PortDirection.input);
      createPort(_wrName(w, 'addr'), PortDirection.input, width: addrWidth);
      createPort(_wrName(w, 'data'), PortDirection.input, width: dataWidth);
      createPort(_wrName(w, 'ready'), PortDirection.output);
    }
    if (byteWrite) {
      createPort('wr_strb', PortDirection.input, width: dataWidth ~/ 8);
    }
    _wrStrb = byteWrite ? input('wr_strb') : null;

    final clk = input('clk');
    final reset = input('reset');
    final rdAddrs = [
      for (var r = 0; r < numReadPorts; r++) input('rd${r}_addr'),
    ];
    final rdDatas = [for (var r = 0; r < numReadPorts; r++) readData(r)];
    // Writes during reset are dropped, so all backends agree.
    final wrEns = [
      for (var w = 0; w < numWritePorts; w++)
        (input(_wrName(w, 'en')) & ~reset).named('wrEnLive_$w'),
    ];
    final wrAddrs = [
      for (var w = 0; w < numWritePorts; w++) input(_wrName(w, 'addr')),
    ];
    final wrDatas = [
      for (var w = 0; w < numWritePorts; w++) input(_wrName(w, 'data')),
    ];
    final wrReadys = [for (var w = 0; w < numWritePorts; w++) writeReady(w)];

    final isIce40Ebr =
        target is HarborFpgaTarget && target.vendor == HarborFpgaVendor.ice40;
    final isEcp5Ebr =
        target is HarborFpgaTarget && target.vendor == HarborFpgaVendor.ecp5;
    // Xilinx uses its block RAM only for the single-write, single-bank shape.
    // A multi-write / banked Xilinx config falls through to the flop backend,
    // matching the prior behaviour (a Xilinx RAMB multi-write backend is the
    // same Phase 2 follow-up as the Lattice ones).
    final isM9k =
        target is HarborFpgaTarget &&
        target.vendor == HarborFpgaVendor.cyclone4 &&
        numWritePorts == 1 &&
        numBanks == 1;
    final isXilinxBram =
        target is HarborFpgaTarget &&
        (target.vendor == HarborFpgaVendor.vivado ||
            target.vendor == HarborFpgaVendor.openXc7) &&
        numWritePorts == 1 &&
        numBanks == 1;

    if ((isIce40Ebr || isEcp5Ebr) && (numWritePorts != 1 || numBanks != 1)) {
      // Banked multi-write EBR is project_hdl_dualissue Phase 2.
      throw UnimplementedError(
        'EBR backend currently supports a single write port and a single '
        'bank (got numWritePorts=$numWritePorts, numBanks=$numBanks).',
      );
    }

    if (isEcp5Ebr && readDuringWrite == HarborReadDuringWrite.readFirst) {
      throw ArgumentError(
        'readDuringWrite readFirst is not available on the ECP5 backend. The '
        'DP16KD does not define the read of one port when the other port '
        'writes the same address on the same edge. Use writeFirst or '
        'dontCare.',
      );
    }

    final bramLatency = blockRamReadLatency(
      target,
      numWritePorts: numWritePorts,
      numBanks: numBanks,
    );
    if (bramLatency != null &&
        readLatency != bramLatency &&
        !(isEcp5Ebr && readLatency == 2)) {
      final vendorName = (target as HarborFpgaTarget).vendor.name;
      throw ArgumentError(
        'forceReadLatency ($readLatency) must equal the block RAM read '
        'latency ($bramLatency) of the $vendorName backend'
        '${isEcp5Ebr ? ', or be 2 to use the output register' : ''}.',
      );
    }

    if (isIce40Ebr || isEcp5Ebr) {
      if (isIce40Ebr) {
        _buildIce40Ebr(clk, rdAddrs, rdDatas, wrEns[0], wrAddrs[0], wrDatas[0]);
      } else {
        _buildEcp5Ebr(clk, rdAddrs, rdDatas, wrEns[0], wrAddrs[0], wrDatas[0]);
      }
      wrReadys[0] <= ~reset;
    } else if (isM9k) {
      _buildM9k(clk, rdAddrs, rdDatas, wrEns[0], wrAddrs[0], wrDatas[0]);
      wrReadys[0] <= ~reset;
    } else if (isXilinxBram) {
      final plan = xilinxBramPlan(
        depth: numEntries,
        width: dataWidth,
        readPorts: numReadPorts,
        byteWrite: byteWrite,
      );
      (plan.shape.sdp ? _buildXilinxSdp : _buildXilinxTdp)(
        plan.shape,
        clk,
        rdAddrs,
        rdDatas,
        wrEns[0],
        wrAddrs[0],
        wrDatas[0],
      );
      wrReadys[0] <= ~reset;
    } else if (writeBufferDepth > 0 && numWritePorts > 1) {
      // A single write port never collides, so the buffer is only built for
      // multi-write configs. Implemented for the 2-write-port case (IssueWidth
      // caps commit width at 2).
      if (numWritePorts != 2) {
        throw UnimplementedError(
          'write buffer is implemented for numWritePorts==2 '
          '(got $numWritePorts).',
        );
      }
      if (readLatency != 0) {
        // Registered-read latency is wired for the single-write simple flop and
        // the ECP5 EBR (the in-order EBR target). The buffered multi-write path
        // (OoO dual-commit) does not pipeline its bypassed read yet.
        throw UnimplementedError(
          'readLatency > 0 is not supported with the write-buffered backend '
          '(got readLatency=$readLatency).',
        );
      }
      _buildBankedFlopBuffered(
        clk,
        reset,
        rdAddrs,
        rdDatas,
        wrEns,
        wrAddrs,
        wrDatas,
        wrReadys,
      );
    } else {
      _buildBankedFlop(
        clk,
        reset,
        rdAddrs,
        rdDatas,
        wrEns,
        wrAddrs,
        wrDatas,
        wrReadys,
      );
    }
  }

  /// Bank index (low [_bankBits] of the register address).
  Logic _bankOf(Logic addr) =>
      _bankBits == 0 ? Const(0, width: 1) : addr.slice(_bankBits - 1, 0);

  /// Pipelines [d] through [n] flip-flops on [clk]. Read data is transient and
  /// the consumer gates on a read handshake aligned to the same latency, so no
  /// reset is needed. Returns [d] unchanged when [n] == 0.
  Logic _registerN(Logic clk, Logic d, int n, String name) {
    var s = d;
    for (var i = 0; i < n; i++) {
      final q = Logic(name: '${name}_q$i', width: d.width);
      Sequential(clk, [q < s]);
      s = q;
    }
    return s;
  }

  /// Gives [ram] the write-first behavior: when read port [r] reads the entry
  /// that is written in the same cycle, the write data replaces the block RAM
  /// output. The compare is delayed by [readLatency] to match the RAM read.
  /// The other modes use the native block output and return [ram].
  Logic _rdwBypass(
    Logic clk,
    int r,
    Logic wrEn,
    Logic wrAddr,
    Logic wrData,
    Logic rdAddr,
    Logic ram,
  ) {
    if (readDuringWrite != HarborReadDuringWrite.writeFirst) return ram;
    final hit = _registerN(
      clk,
      (wrEn & wrAddr.eq(rdAddr)).named('rfRdwHit_$r'),
      readLatency,
      'rfRdwHitQ_$r',
    );
    final data = _registerN(clk, wrData, readLatency, 'rfRdwData_$r');
    final strb = _wrStrb;
    if (strb == null) return mux(hit, data, ram).named('rfRead_$r');
    final strbQ = _registerN(clk, strb, readLatency, 'rfRdwStrb_$r');
    return [
      for (var l = 0; l < strb.width; l++)
        mux(
          hit & strbQ[l],
          data.getRange(l * 8, l * 8 + 8),
          ram.getRange(l * 8, l * 8 + 8),
        ),
    ].rconcat().named('rfRead_$r');
  }

  /// X in the whole of [old] where [en] is high and the write changes a
  /// byte.
  Logic _collisionX(Logic old, Logic en) {
    final strb = _wrStrb;
    return mux(
      strb == null ? en : en & strb.or(),
      Const(LogicValue.filled(old.width, LogicValue.x), width: old.width),
      old,
    );
  }

  /// The sim group of the cells that hold one read word, so a don't-care
  /// collision makes the whole word X. Null in the other modes.
  HarborRamSimGroup? _simGroup() =>
      readDuringWrite == HarborReadDuringWrite.dontCare
      ? HarborRamSimGroup()
      : null;

  /// [data] where [en] is high, with only the strobed bytes under
  /// [byteWrite]. Elsewhere [old].
  Logic _mergeBytes(Logic data, Logic old, [Logic? en]) {
    final strb = _wrStrb;
    if (strb == null) return en == null ? data : mux(en, data, old);
    return [
      for (var l = 0; l < strb.width; l++)
        mux(
          en == null ? strb[l] : en & strb[l],
          data.getRange(l * 8, l * 8 + 8),
          old.getRange(l * 8, l * 8 + 8),
        ),
    ].rconcat();
  }

  /// Number of block RAMs of `1 << blockBits` words that hold every entry.
  /// A deep file puts contiguous entry ranges into different blocks.
  int _depthBlocks(int blockBits) =>
      (numEntries + (1 << blockBits) - 1) >> blockBits;

  /// The word address of [a] in its depth block, zero extended to [width].
  Logic _blockAddr(Logic a, int blockBits, int width) =>
      (a.width > blockBits ? a.getRange(0, blockBits) : a).zeroExtend(width);

  /// Write enable of depth block [d].
  Logic _depthWrite(Logic wrEn, Logic wrAddr, int d, int blockBits) =>
      addrWidth > blockBits
      ? wrEn & wrAddr.getRange(blockBits, addrWidth).eq(d)
      : wrEn;

  /// Selects the word of the depth block that [rdAddr] reads. The select is
  /// delayed by [readLatency] to match the RAM read.
  Logic _depthSelect(
    Logic clk,
    int r,
    Logic rdAddr,
    List<Logic> words,
    int blockBits,
  ) {
    if (words.length == 1) return words.first;
    final block = _registerN(
      clk,
      rdAddr.getRange(blockBits, addrWidth),
      readLatency,
      'rfBramDepthQ_$r',
    );
    // Balanced tree, one select bit per level. An odd last word passes up.
    var level = words;
    for (var bit = 0; level.length > 1; bit++) {
      level = [
        for (var i = 0; i < level.length; i += 2)
          i + 1 < level.length
              ? mux(block[bit], level[i + 1], level[i])
              : level[i],
      ];
    }
    return level.first;
  }

  /// iCE40 EBR-backed storage. One SB_RAM40_4K copy per read port (the EBR is
  /// single-read-port), `ceil(dataWidth/16)` wide and one block deep per 256
  /// entries (the default 256x16 mode). Read clock is inverted so the
  /// registered read completes mid-cycle. Single write port, single bank.
  void _buildIce40Ebr(
    Logic clk,
    List<Logic> rdAddrs,
    List<Logic> rdDatas,
    Logic wrEn,
    Logic wrAddr,
    Logic wrData,
  ) {
    const ebrWidth = 16;
    const ebrAddrBits = 11;
    // Mode 0 (256x16) uses RADDR[7:0] and WADDR[7:0].
    const blockBits = 8;
    final widthEbrs = (dataWidth + ebrWidth - 1) ~/ ebrWidth;
    final depthEbrs = _depthBlocks(blockBits);

    final wrAddrExt = _blockAddr(wrAddr, blockBits, ebrAddrBits);

    for (var r = 0; r < rdAddrs.length; r++) {
      final rdAddrExt = _blockAddr(rdAddrs[r], blockBits, ebrAddrBits);
      final words = <Logic>[];

      for (var d = 0; d < depthEbrs; d++) {
        final blockWrite = _depthWrite(wrEn, wrAddr, d, blockBits);
        final slices = <Logic>[];

        for (var w = 0; w < widthEbrs; w++) {
          final lo = w * ebrWidth;
          final hi = (lo + ebrWidth) > dataWidth ? dataWidth : lo + ebrWidth;
          final sliceWidth = hi - lo;

          // Negative-edge-read EBR: read completes mid-cycle so it appears
          // combinational to the posedge pipeline, while staying in the clk
          // domain (RCLK = clk, the falling edge is internal), phase-related,
          // so the read of a posedge-launched address is timed correctly.
          final ebr = Ice40SbRam40_4kNR(name: 'ebr_r${r}_d${d}_w$w');
          addSubModule(ebr);

          // Write port (posedge).
          ebr.input('WCLK').srcConnection! <= clk;
          ebr.input('WCLKE').srcConnection! <= Const(1);
          ebr.input('WE').srcConnection! <= blockWrite;
          ebr.input('WADDR').srcConnection! <= wrAddrExt;
          ebr.input('WDATA').srcConnection! <=
              wrData.getRange(lo, hi).zeroExtend(ebrWidth);
          // MASK is a no-write mask. 0 writes every bit.
          ebr.input('MASK').srcConnection! <=
              (_wrStrb == null
                  ? Const(0, width: ebrWidth)
                  : [
                      for (var b = 0; b < ebrWidth; b++)
                        lo + b < dataWidth
                            ? ~_wrStrb![(lo + b) ~/ 8]
                            : Const(0),
                    ].rconcat());

          // Read port (negedge of clk, internal to the NR primitive, whose
          // read clock port is RCLKN).
          ebr.input('RCLKN').srcConnection! <= clk;
          ebr.input('RCLKE').srcConnection! <= Const(1);
          ebr.input('RE').srcConnection! <= Const(1);
          ebr.input('RADDR').srcConnection! <= rdAddrExt;

          slices.add(ebr.output('RDATA').getRange(0, sliceWidth));
        }
        words.add(
          slices.length == 1
              ? slices.first.zeroExtend(dataWidth)
              : slices.rconcat().getRange(0, dataWidth),
        );
      }

      // The negedge read comes before the write edge, so it gives the old
      // word. Write-first needs the bypass.
      final selected = _depthSelect(clk, r, rdAddrs[r], words, blockBits);
      final raw = readDuringWrite == HarborReadDuringWrite.dontCare
          ? _collisionX(selected, wrEn & wrAddr.eq(rdAddrs[r]))
          : _rdwBypass(clk, r, wrEn, wrAddr, wrData, rdAddrs[r], selected);

      // x0 reads as zero (only when entry 0 is reserved).
      rdDatas[r] <=
          (reservedZero
              ? mux(
                  rdAddrs[r].eq(Const(0, width: addrWidth)),
                  Const(0, width: dataWidth),
                  raw,
                )
              : raw);
    }
  }

  /// ECP5 EBR-backed storage. One set of DP16KD blocks per read port: port A
  /// is the shared write port and port B is that port's read, both on the
  /// posedge of clk. The read is registered ([readLatency] == 1), which keeps it
  /// off the combinational ALU path. The consumer aligns its read handshake to
  /// the extra cycle. The blocks use x9 mode, `ceil(dataWidth/9)` wide and one
  /// block deep per 2048 entries for each read port. Single write port, single
  /// bank.
  void _buildEcp5Ebr(
    Logic clk,
    List<Logic> rdAddrs,
    List<Logic> rdDatas,
    Logic wrEn,
    Logic wrAddr,
    Logic wrData,
  ) {
    const ebrWidth = 9;
    const ebrAddrBits = 14;
    const blockBits = ebrAddrBits - 3;
    // With byte writes each block holds one byte, so its WE is that byte.
    final sliceBits = byteWrite ? 8 : ebrWidth;
    final widthEbrs = (dataWidth + sliceBits - 1) ~/ sliceBits;
    final depthEbrs = _depthBlocks(blockBits);
    // x9 addressing: the word index sits in AD[13:3], low 3 bits tied zero.
    // An x18 write needs its byte enables in AD[1:0]. x9 is the mode that
    // silicon tests showed to work, so it stays.
    Logic toAd(Logic a) =>
        [_blockAddr(a, blockBits, blockBits), Const(0, width: 3)].concat();
    final wrAd = toAd(wrAddr);

    for (var r = 0; r < rdAddrs.length; r++) {
      final rdAd = toAd(rdAddrs[r]);
      final words = <Logic>[];

      for (var d = 0; d < depthEbrs; d++) {
        final blockWrite = _depthWrite(wrEn, wrAddr, d, blockBits);
        final slices = <Logic>[];
        final group = _simGroup();

        for (var w = 0; w < widthEbrs; w++) {
          final lo = w * sliceBits;
          final hi = (lo + sliceBits) > dataWidth ? dataWidth : lo + sliceBits;
          final sliceWidth = hi - lo;

          // Separate write and read ports, so a write does not take the read
          // port away. The same-entry case is the bypass below.
          final bram = Ecp5Dp16kd(
            name: 'rf_ebr_r${r}_d${d}_w$w',
            dataWidthA: ebrWidth,
            dataWidthB: ebrWidth,
            clkA: clk,
            ceA: Const(1),
            weA: _laneWrite(blockWrite, byteWrite ? w : 0),
            oceA: Const(0),
            rstA: Const(0),
            adA: wrAd,
            diA: wrData.getRange(lo, hi).zeroExtend(ebrWidth),
            clkB: clk,
            ceB: Const(1),
            weB: Const(0),
            regModeB: readLatency == 2 ? 'OUTREG' : 'NOREG',
            oceB: Const(readLatency == 2 ? 1 : 0),
            rstB: Const(0),
            adB: rdAd,
            diB: Const(0, width: ebrWidth),
            simGroup: group,
          );

          slices.add(bram.doB.getRange(0, sliceWidth));
        }
        words.add(
          slices.length == 1
              ? slices.first.zeroExtend(dataWidth)
              : slices.rconcat().getRange(0, dataWidth),
        );
      }

      // Lattice does not define the read data when the other port writes the
      // same address at the same edge, so the bypass supplies it.
      final raw = _rdwBypass(
        clk,
        r,
        wrEn,
        wrAddr,
        wrData,
        rdAddrs[r],
        _depthSelect(clk, r, rdAddrs[r], words, blockBits),
      );

      // x0 reads as zero (only when entry 0 is reserved). The BRAM read is
      // registered (readLatency cycles), so the x0 test is delayed to match the
      // address that was actually read.
      if (reservedZero) {
        final isX0 = _registerN(
          clk,
          rdAddrs[r].eq(Const(0, width: addrWidth)),
          readLatency,
          'rfEbrX0_$r',
        );
        rdDatas[r] <= mux(isX0, Const(0, width: dataWidth), raw);
      } else {
        rdDatas[r] <= raw;
      }
    }
  }

  /// Cyclone IV M9K storage by inference. Each read port takes its own set of
  /// M9K blocks, so a 32x32 file with 2 read ports takes 8 M9K. One memory per
  /// read port, and with [byteWrite] one memory per byte lane, so that each
  /// lane has its own write enable. The read is registered and gives the old
  /// word on a same-edge write, so write-first adds the bypass. Single write
  /// port, single bank.
  void _buildM9k(
    Logic clk,
    List<Logic> rdAddrs,
    List<Logic> rdDatas,
    Logic wrEn,
    Logic wrAddr,
    Logic wrData,
  ) {
    final laneWidth = byteWrite ? 8 : dataWidth;
    final lanes = dataWidth ~/ laneWidth;
    for (var r = 0; r < rdAddrs.length; r++) {
      final words = [
        for (var l = 0; l < lanes; l++)
          HarborDualClockBram(
            wrClk: clk,
            wrEn: _laneWrite(wrEn, l),
            wrAddr: wrAddr,
            wrData: wrData.getRange(l * laneWidth, (l + 1) * laneWidth),
            rdClk: clk,
            rdReset: Const(0),
            rdEn: Const(1),
            rdAddr: rdAddrs[r],
            width: laneWidth,
            depth: numEntries,
            primitive: HarborBlockRam.m9k,
            name: 'rf_m9k_r${r}_l$l',
          ).rdData,
      ];
      final stored = lanes == 1 ? words.first : words.rconcat();
      final raw = readDuringWrite == HarborReadDuringWrite.writeFirst
          ? _rdwBypass(clk, r, wrEn, wrAddr, wrData, rdAddrs[r], stored)
          : stored;
      rdDatas[r] <=
          (reservedZero
              ? mux(
                  _registerN(
                    clk,
                    rdAddrs[r].eq(Const(0, width: addrWidth)),
                    readLatency,
                    'rfM9kX0_$r',
                  ),
                  Const(0, width: dataWidth),
                  raw,
                )
              : raw);
    }
  }

  /// WRITE_MODE of the block RAM write port. With READ_FIRST a read of the
  /// other port on the same edge gives the old word. With WRITE_FIRST that
  /// read is not valid (UG473), which is what don't-care permits.
  String get _xilinxWriteMode =>
      readDuringWrite == HarborReadDuringWrite.dontCare
      ? 'WRITE_FIRST'
      : 'READ_FIRST';

  /// Name prefix of the cells of [s]. The shapes from before the chooser
  /// keep their names.
  static String _xilinxCellName(XilinxBramShape s) =>
      switch ((s.cell, s.portWidth)) {
        (XilinxBramCell.ramb36, 36) => 'rf_bram',
        (XilinxBramCell.ramb36, 18) => 'rf_x18',
        (XilinxBramCell.ramb36, 72) => 'rf_sdp72',
        (XilinxBramCell.ramb36, final w) => 'rf_b36x$w',
        (XilinxBramCell.ramb18, final w) => 'rf_b18x$w',
      };

  /// The address pins of a cell of [s] for word [a]. The word index sits
  /// above the low bits that the width does not use (UG473, tables 1-11 to
  /// 1-14). Those bits and bit 15 of a RAMB36E1 are tied high.
  Logic _xilinxAddr(XilinxBramShape s, Logic a) {
    final b36 = s.cell == XilinxBramCell.ramb36;
    final low = (b36 ? 15 : 14) - s.depthBits;
    return [
      if (b36) Const(1, width: 1),
      _blockAddr(a, s.depthBits, s.depthBits),
      if (low > 0) Const((1 << low) - 1, width: low),
    ].concat().getRange(0, b36 ? 16 : 14);
  }

  /// A new cell of [s].
  BridgeModule _xilinxCell(
    XilinxBramShape s,
    String name,
    HarborRamSimGroup? group,
  ) {
    final w = s.portWidth;
    final sdp = s.sdp;
    final cell = s.cell == XilinxBramCell.ramb36
        ? XilinxRamb36e1(
            name: name,
            ramMode: sdp ? 'SDP' : 'TDP',
            readWidthA: w,
            writeWidthA: sdp ? 0 : w,
            readWidthB: sdp ? 0 : w,
            writeWidthB: w,
            writeModeA: _xilinxWriteMode,
            writeModeB: sdp ? _xilinxWriteMode : null,
            simGroup: group,
          )
        : XilinxRamb18e1(
            name: name,
            ramMode: sdp ? 'SDP' : 'TDP',
            readWidthA: w,
            writeWidthA: sdp ? 0 : w,
            readWidthB: sdp ? 0 : w,
            writeWidthB: w,
            writeModeA: _xilinxWriteMode,
            writeModeB: sdp ? _xilinxWriteMode : null,
            simGroup: group,
          );
    addSubModule(cell);
    return cell;
  }

  /// Read port [r] output: the bypass for write-first, then x0 as zero
  /// (only when entry 0 is reserved), delayed to match the read latency.
  void _xilinxRead(
    Logic clk,
    int r,
    Logic wrEn,
    Logic wrAddr,
    Logic wrData,
    Logic rdAddr,
    Logic rdData,
    Logic rawBram,
    String x0Name,
  ) {
    final raw = _rdwBypass(clk, r, wrEn, wrAddr, wrData, rdAddr, rawBram);
    if (reservedZero) {
      final isX0 = _registerN(
        clk,
        rdAddr.eq(Const(0, width: addrWidth)),
        readLatency,
        '$x0Name$r',
      );
      rdData <= mux(isX0, Const(0, width: dataWidth), raw);
    } else {
      rdData <= raw;
    }
  }

  /// Xilinx 7-series storage in simple dual-port cells: RAMB36E1 x72 or
  /// RAMB18E1 x36. Port A reads and port B writes, with one write enable for
  /// each byte (UG473, table 1-15). Each read port gets its own copy. A read
  /// of the word that is written in the same cycle is a port collision. For
  /// write-first, READ_FIRST on the write port returns the old word and the
  /// bypass replaces only the written bytes.
  void _buildXilinxSdp(
    XilinxBramShape shape,
    Logic clk,
    List<Logic> rdAddrs,
    List<Logic> rdDatas,
    Logic wrEn,
    Logic wrAddr,
    Logic wrData,
  ) {
    final pinBits = shape.cell == XilinxBramCell.ramb36 ? 32 : 16;
    final blockData = shape.dataBits;
    final blockBits = shape.depthBits;
    final lanes = blockData ~/ 8;
    final widthBlocks = (dataWidth + blockData - 1) ~/ blockData;
    final depthBlocks = _depthBlocks(blockBits);
    final cellName = _xilinxCellName(shape);

    final wrAd = _xilinxAddr(shape, wrAddr);
    final tileWrites = [
      for (var w = 0; w < widthBlocks; w++)
        widthBlocks == 1
            ? wrData.zeroExtend(blockData)
            : wrData
                  .getRange(w * blockData, _tileEnd(w, blockData))
                  .zeroExtend(blockData),
    ];

    for (var r = 0; r < rdAddrs.length; r++) {
      final rdAd = _xilinxAddr(shape, rdAddrs[r]);
      final depthWords = <Logic>[];

      for (var d = 0; d < depthBlocks; d++) {
        final blockWrite = _depthWrite(wrEn, wrAddr, d, blockBits);
        final slices = <Logic>[];
        final group = _simGroup();
        for (var w = 0; w < widthBlocks; w++) {
          final lo = w * blockData;
          final hi = _tileEnd(w, blockData);
          final enabled = (hi - lo + 7) ~/ 8;
          final bram = _xilinxCell(
            shape,
            widthBlocks == 1
                ? '${cellName}_r${r}_d$d'
                : '${cellName}_r${r}_d${d}_w$w',
            group,
          );

          bram.input('CLKARDCLK').srcConnection! <= clk;
          bram.input('ENARDEN').srcConnection! <= Const(1);
          bram.input('ADDRARDADDR').srcConnection! <= rdAd;
          bram.input('WEA').srcConnection! <=
              Const(0, width: bram.input('WEA').width);
          bram.input('REGCEAREGCE').srcConnection! <= Const(0);
          bram.input('RSTRAMARSTRAM').srcConnection! <= Const(0);
          bram.input('DIADI').srcConnection! <=
              tileWrites[w].getRange(0, pinBits);
          bram.input('DIPADIP').srcConnection! <= Const(0, width: pinBits ~/ 8);

          bram.input('CLKBWRCLK').srcConnection! <= clk;
          bram.input('ENBWREN').srcConnection! <= blockWrite;
          bram.input('ADDRBWRADDR').srcConnection! <= wrAd;
          bram.input('WEBWE').srcConnection! <=
              [
                for (var lane = 0; lane < lanes; lane++)
                  lane < enabled
                      ? _laneWrite(blockWrite, w * lanes + lane)
                      : Const(0),
              ].rconcat();
          bram.input('REGCEB').srcConnection! <= Const(0);
          bram.input('RSTRAMB').srcConnection! <= Const(0);
          bram.input('DIBDI').srcConnection! <=
              tileWrites[w].getRange(pinBits, 2 * pinBits);
          bram.input('DIPBDIP').srcConnection! <= Const(0, width: pinBits ~/ 8);

          final readWord = [
            bram.output('DOADO'),
            bram.output('DOBDO'),
          ].rconcat().getRange(0, blockData);
          if (widthBlocks == 1) {
            depthWords.add(readWord.getRange(0, dataWidth));
          } else {
            slices.add(readWord.getRange(0, hi - lo));
          }
        }
        if (widthBlocks > 1) {
          depthWords.add(slices.rconcat().getRange(0, dataWidth));
        }
      }

      _xilinxRead(
        clk,
        r,
        wrEn,
        wrAddr,
        wrData,
        rdAddrs[r],
        rdDatas[r],
        _depthSelect(clk, r, rdAddrs[r], depthWords, blockBits),
        shape.cell == XilinxBramCell.ramb36 ? 'rfSdp72X0_' : 'rfBramX0_',
      );
    }
  }

  /// The end bit of width tile [w] of [tileBits] bits.
  int _tileEnd(int w, int tileBits) =>
      (w + 1) * tileBits > dataWidth ? dataWidth : (w + 1) * tileBits;

  /// Xilinx 7-series storage in true dual-port cells of any width from x1
  /// to x36. Port A is the shared write port and port B is the read of one
  /// read port, both on the posedge of clk. The read is registered
  /// ([readLatency] == 1). The write enables follow the byte strobe. A
  /// narrow cell holds bits of one byte and uses only WE[0] (UG473, byte
  /// wide write enable). A read of the word that is written in the same
  /// cycle is a port collision. For write-first, READ_FIRST on the write
  /// port returns the old word and the bypass replaces only the written
  /// bytes.
  void _buildXilinxTdp(
    XilinxBramShape shape,
    Logic clk,
    List<Logic> rdAddrs,
    List<Logic> rdDatas,
    Logic wrEn,
    Logic wrAddr,
    Logic wrData,
  ) {
    final b36 = shape.cell == XilinxBramCell.ramb36;
    final pinBits = b36 ? 32 : 16;
    final weaBits = b36 ? 4 : 2;
    final blockData = shape.dataBits;
    final blockBits = shape.depthBits;
    final enables = shape.writeEnables;
    final widthBlocks = (dataWidth + blockData - 1) ~/ blockData;
    final depthBlocks = _depthBlocks(blockBits);
    final cellName = _xilinxCellName(shape);
    final wrAd = _xilinxAddr(shape, wrAddr);

    for (var r = 0; r < rdAddrs.length; r++) {
      final rdAd = _xilinxAddr(shape, rdAddrs[r]);
      final depthWords = <Logic>[];
      for (var d = 0; d < depthBlocks; d++) {
        final blockWrite = _depthWrite(wrEn, wrAddr, d, blockBits);
        final slices = <Logic>[];
        final group = _simGroup();
        for (var w = 0; w < widthBlocks; w++) {
          final lo = w * blockData;
          final hi = _tileEnd(w, blockData);
          final bram = _xilinxCell(shape, '${cellName}_r${r}_d${d}_w$w', group);
          final we = [
            for (var i = 0; i < enables; i++)
              _laneWrite(blockWrite, w * blockData ~/ 8 + i),
          ];

          bram.input('CLKARDCLK').srcConnection! <= clk;
          bram.input('ENARDEN').srcConnection! <= Const(1);
          bram.input('ADDRARDADDR').srcConnection! <= wrAd;
          bram.input('DIADI').srcConnection! <=
              wrData.getRange(lo, hi).zeroExtend(pinBits);
          bram.input('DIPADIP').srcConnection! <= Const(0, width: pinBits ~/ 8);
          bram.input('WEA').srcConnection! <=
              (enables == weaBits
                  ? we.rconcat()
                  : [
                      Const(0, width: weaBits - enables),
                      ...we.reversed,
                    ].concat());
          bram.input('REGCEAREGCE').srcConnection! <= Const(0);
          bram.input('RSTRAMARSTRAM').srcConnection! <= Const(0);

          bram.input('CLKBWRCLK').srcConnection! <= clk;
          bram.input('ENBWREN').srcConnection! <= Const(1);
          bram.input('WEBWE').srcConnection! <=
              Const(0, width: bram.input('WEBWE').width);
          bram.input('ADDRBWRADDR').srcConnection! <= rdAd;
          bram.input('DIBDI').srcConnection! <= Const(0, width: pinBits);
          bram.input('DIPBDIP').srcConnection! <= Const(0, width: pinBits ~/ 8);
          bram.input('REGCEB').srcConnection! <= Const(0);
          bram.input('RSTRAMB').srcConnection! <= Const(0);

          slices.add(bram.output('DOBDO').getRange(0, hi - lo));
        }
        depthWords.add(
          slices.length == 1
              ? slices.first.zeroExtend(dataWidth)
              : slices.rconcat().getRange(0, dataWidth),
        );
      }

      _xilinxRead(
        clk,
        r,
        wrEn,
        wrAddr,
        wrData,
        rdAddrs[r],
        rdDatas[r],
        _depthSelect(clk, r, rdAddrs[r], depthWords, blockBits),
        b36 && shape.portWidth == 18 ? 'rfX18X0_' : 'rfBramX0_',
      );
    }
  }

  /// Flop array with combinational read plus the backend-independent write
  /// arbiter (banking + stall-on-conflict). Used for simulation and ASIC
  /// std-cell targets.
  void _buildBankedFlop(
    Logic clk,
    Logic reset,
    List<Logic> rdAddrs,
    List<Logic> rdDatas,
    List<Logic> wrEns,
    List<Logic> wrAddrs,
    List<Logic> wrDatas,
    List<Logic> wrReadys,
  ) {
    final storage = List<Logic>.generate(
      numEntries,
      (i) => Logic(name: 'reg_$i', width: dataWidth),
    );
    _storage = storage;

    final zeroAddr = Const(0, width: addrWidth);
    final zeroData = Const(0, width: dataWidth);

    // Per write port, whether it targets bank b this cycle.
    List<Logic> enToBank(int b) => [
      for (var w = 0; w < numWritePorts; w++)
        numBanks == 1
            ? wrEns[w]
            : (wrEns[w] & _bankOf(wrAddrs[w]).eq(Const(b, width: _bankBits)))
                  .named('en_w${w}_b$b'),
    ];

    // Per-bank arbitration result.
    final bankWinAddr = <Logic>[]; // serviced address (oldest writer's addr)
    final bankWinData = <Logic>[]; // value to write (youngest with that addr)
    final bankWinEn = <Logic>[]; // any write to this bank
    final perBankEn = <List<Logic>>[];

    for (var b = 0; b < numBanks; b++) {
      final en = enToBank(b);
      perBankEn.add(en);

      // Serviced address: oldest (lowest-indexed) enabled writer wins. Apply
      // ports high→low so the lowest index is applied last and takes priority.
      var winAddr = zeroAddr as Logic;
      for (var w = numWritePorts - 1; w >= 0; w--) {
        winAddr = mux(en[w], wrAddrs[w], winAddr);
      }
      winAddr = winAddr.named('bankWinAddr_$b');
      bankWinAddr.add(winAddr);

      // Value: youngest (highest-indexed) writer whose address matches the
      // serviced address wins (write-after-write to the same register).
      var winData = zeroData as Logic;
      for (var w = 0; w < numWritePorts; w++) {
        final sel = (en[w] & wrAddrs[w].eq(winAddr)).named('winsel_w${w}_b$b');
        winData = mux(sel, wrDatas[w], winData);
      }
      bankWinData.add(winData.named('bankWinData_$b'));

      var any = en[0];
      for (var w = 1; w < numWritePorts; w++) {
        any = any | en[w];
      }
      bankWinEn.add(any.named('bankWinEn_$b'));
    }

    // Ready/back-pressure: a write port is accepted when it is not requesting,
    // or its address equals the serviced address of its bank (so the oldest
    // distinct-address writer and any same-address writers are accepted. A
    // younger writer to a different address in the same bank is stalled).
    for (var w = 0; w < numWritePorts; w++) {
      Logic servicedForPort;
      if (numBanks == 1) {
        servicedForPort = bankWinAddr[0];
      } else {
        servicedForPort = bankWinAddr[0];
        final bankSel = _bankOf(wrAddrs[w]);
        for (var b = 1; b < numBanks; b++) {
          servicedForPort = mux(
            bankSel.eq(Const(b, width: _bankBits)),
            bankWinAddr[b],
            servicedForPort,
          );
        }
      }
      wrReadys[w] <=
          (~reset & (~wrEns[w] | wrAddrs[w].eq(servicedForPort))).named(
            'wrReady_$w',
          );
    }

    // Storage update: each entry follows its bank's winning write. When
    // [reservedZero], entry 0 (x0) is never stored, otherwise it is a normal
    // entry.
    final firstEntry = reservedZero ? 1 : 0;
    final writes = [
      for (var entry = firstEntry; entry < numEntries; entry++)
        If(
          bankWinEn[entry % numBanks] &
              bankWinAddr[entry % numBanks].eq(Const(entry, width: addrWidth)),
          then: [
            storage[entry] <
                _mergeBytes(bankWinData[entry % numBanks], storage[entry]),
          ],
        ),
    ];
    Sequential(clk, [
      if (resetEntries)
        If(
          reset,
          then: [for (final reg in storage) reg < zeroData],
          orElse: writes,
        )
      else
        ...writes,
    ]);

    // Combinational reads. When [reservedZero], entry 0 reads zero, otherwise it
    // reads its stored value. Banking does not constrain reads in the flop
    // model. The combinational result is then pipelined by [readLatency] so the
    // flop model matches the registered EBR read latency (and the +1 read
    // pipeline is simulatable here, off the EBR blackbox).
    final rdComb = [
      for (var r = 0; r < rdAddrs.length; r++)
        Logic(name: 'rdComb_$r', width: dataWidth),
    ];
    Combinational([
      for (var r = 0; r < rdAddrs.length; r++)
        Case(
          rdAddrs[r],
          [
            for (var entry = firstEntry; entry < numEntries; entry++)
              CaseItem(Const(entry, width: addrWidth), [
                rdComb[r] < storage[entry],
              ]),
          ],
          defaultItem: [rdComb[r] < zeroData],
        ),
    ]);
    for (var r = 0; r < rdAddrs.length; r++) {
      if (readDuringWrite == HarborReadDuringWrite.readFirst) {
        rdDatas[r] <= _registerN(clk, rdComb[r], readLatency, 'rfRdLat_$r');
        continue;
      }
      // Read-during-write bypass, matching the fixed Xilinx BRAM path so the
      // flop sim == silicon: a read of the entry being written this cycle
      // returns the write data (write-first forwarding). x0 stays zero.
      Logic bwEn = bankWinEn[0];
      Logic bwAddr = bankWinAddr[0];
      Logic bwData = bankWinData[0];
      if (numBanks > 1) {
        final sel = _bankOf(rdAddrs[r]);
        for (var b = 1; b < numBanks; b++) {
          final isB = sel.eq(Const(b, width: _bankBits));
          bwEn = mux(isB, bankWinEn[b], bwEn);
          bwAddr = mux(isB, bankWinAddr[b], bwAddr);
          if (readDuringWrite == HarborReadDuringWrite.writeFirst) {
            bwData = mux(isB, bankWinData[b], bwData);
          }
        }
      }
      final notZero = reservedZero ? ~rdAddrs[r].eq(zeroAddr) : Const(1);
      final collide = (bwEn & bwAddr.eq(rdAddrs[r]) & notZero).named(
        'rfFlopRdw_$r',
      );
      final read = switch (readDuringWrite) {
        HarborReadDuringWrite.writeFirst => _mergeBytes(
          bwData,
          rdComb[r],
          collide,
        ),
        _ => _collisionX(rdComb[r], collide),
      };
      rdDatas[r] <= _registerN(clk, read, readLatency, 'rfRdLat_$r');
    }
  }

  /// Flop array with per-bank write buffers (depth [writeBufferDepth]). A
  /// same-bank collision, or any write to a bank whose buffer is still
  /// draining, is enqueued instead of stalled. Each bank pops one buffered
  /// write per cycle into storage, and reads bypass pending buffered values so
  /// a committed-but-undrained write stays visible the next cycle (matching the
  /// zero-latency direct-write path). A port stalls (`ready=0`) only when its
  /// bank's buffer is full. The buffer is a packed FIFO (index 0 = oldest).
  /// Implemented for the two-write-port case.
  void _buildBankedFlopBuffered(
    Logic clk,
    Logic reset,
    List<Logic> rdAddrs,
    List<Logic> rdDatas,
    List<Logic> wrEns,
    List<Logic> wrAddrs,
    List<Logic> wrDatas,
    List<Logic> wrReadys,
  ) {
    final d = writeBufferDepth;
    final w = (d + 1).bitLength; // holds a count in [0, d]
    final zeroAddr = Const(0, width: addrWidth);
    final zeroData = Const(0, width: dataWidth);

    final storage = List<Logic>.generate(
      numEntries,
      (i) => Logic(name: 'reg_$i', width: dataWidth),
    );
    _storage = storage;

    Logic enOf(int port, int b) => numBanks == 1
        ? wrEns[port]
        : (wrEns[port] & _bankOf(wrAddrs[port]).eq(Const(b, width: _bankBits)))
              .named('en_w${port}_b$b');

    // Per-bank registered FIFO state + per-bank storage write command.
    final bankWrEn = <Logic>[];
    final bankWrAddr = <Logic>[];
    final bankWrData = <Logic>[];
    // Buffer state, kept for read bypass.
    final bufV = <List<Logic>>[];
    final bufA = <List<Logic>>[];
    final bufD = <List<Logic>>[];

    final port0Ready = <Logic>[];
    final port1Ready = <Logic>[];

    for (var b = 0; b < numBanks; b++) {
      final v = [for (var i = 0; i < d; i++) Logic(name: 'bufV_b${b}_$i')];
      final a = [
        for (var i = 0; i < d; i++)
          Logic(name: 'bufA_b${b}_$i', width: addrWidth),
      ];
      final da = [
        for (var i = 0; i < d; i++)
          Logic(name: 'bufD_b${b}_$i', width: dataWidth),
      ];
      bufV.add(v);
      bufA.add(a);
      bufD.add(da);

      final en0 = enOf(0, b);
      final en1 = enOf(1, b);
      final pop = v[0]; // packed: head valid iff non-empty

      // Survivors after popping the head (shift down by one).
      final surV = [
        for (var i = 0; i < d; i++)
          mux(pop, i + 1 < d ? v[i + 1] : Const(0), v[i]),
      ];
      final surA = [
        for (var i = 0; i < d; i++)
          mux(pop, i + 1 < d ? a[i + 1] : zeroAddr, a[i]),
      ];
      final surD = [
        for (var i = 0; i < d; i++)
          mux(pop, i + 1 < d ? da[i + 1] : zeroData, da[i]),
      ];
      Logic sc = Const(0, width: w);
      for (var i = 0; i < d; i++) {
        sc = (sc + surV[i].zeroExtend(w)).named('sc_b${b}_$i');
      }
      sc = sc.named('survCount_b$b');
      final scLtD = sc.lt(Const(d, width: w)); // slot sc fits
      final scLtDm1 = sc.lt(Const(d - 1, width: w)); // slot sc+1 fits

      // Bank storage write: pop the head, else the oldest incoming directly.
      final hasIncoming = en0 | en1;
      bankWrEn.add((pop | hasIncoming).named('bankWrEn_$b'));
      bankWrAddr.add(mux(pop, a[0], mux(en0, wrAddrs[0], wrAddrs[1])));
      bankWrData.add(mux(pop, da[0], mux(en0, wrDatas[0], wrDatas[1])));

      // Entries to buffer this cycle. port0 (older) is buffered only if it
      // can't write direct (i.e. we popped). Port1 is buffered if popping or
      // if port0 also took the bank.
      final appended0 = (en0 & pop).named('appended0_b$b');
      final appended1 = (en1 & (pop | en0)).named('appended1_b$b');
      final e0Present = appended0 | appended1;
      final e0Addr = mux(appended0, wrAddrs[0], wrAddrs[1]);
      final e0Data = mux(appended0, wrDatas[0], wrDatas[1]);
      final e0Acc = e0Present & scLtD;
      final e1Present = appended0 & appended1; // both → second entry is port1
      final e1Acc = e1Present & scLtDm1;

      final nextV = <Logic>[];
      final nextA = <Logic>[];
      final nextD = <Logic>[];
      for (var j = 0; j < d; j++) {
        final placeE0 = (e0Acc & sc.eq(Const(j, width: w))).named(
          'pe0_b${b}_$j',
        );
        final placeE1 = j >= 1
            ? (e1Acc & sc.eq(Const(j - 1, width: w))).named('pe1_b${b}_$j')
            : Const(0);
        nextV.add((surV[j] | placeE0 | placeE1).named('nextV_b${b}_$j'));
        nextA.add(
          mux(
            surV[j],
            surA[j],
            mux(placeE0, e0Addr, mux(placeE1, wrAddrs[1], zeroAddr)),
          ),
        );
        nextD.add(
          mux(
            surV[j],
            surD[j],
            mux(placeE0, e0Data, mux(placeE1, wrDatas[1], zeroData)),
          ),
        );
      }

      Sequential(clk, [
        If(
          reset,
          then: [for (var i = 0; i < d; i++) v[i] < Const(0)],
          orElse: [
            for (var i = 0; i < d; i++) ...[
              v[i] < nextV[i],
              a[i] < nextA[i],
              da[i] < nextD[i],
            ],
          ],
        ),
      ]);

      // Readiness for the ports that target this bank (trivially 1 for ports
      // that don't, so the cross-bank AND below picks the real bank).
      port0Ready.add(
        (~en0 | mux(pop, appended0 & scLtD, Const(1))).named('p0r_b$b'),
      );
      final direct1 = ~pop & ~en0 & en1;
      port1Ready.add(
        (~en1 | direct1 | (appended1 & mux(appended0, scLtDm1, scLtD))).named(
          'p1r_b$b',
        ),
      );
    }

    // A write port is ready iff accepted in its target bank (and trivially
    // ready in the others).
    var p0 = port0Ready[0];
    var p1 = port1Ready[0];
    for (var b = 1; b < numBanks; b++) {
      p0 = p0 & port0Ready[b];
      p1 = p1 & port1Ready[b];
    }
    wrReadys[0] <= (p0 & ~reset).named('wrReady_0');
    wrReadys[1] <= (p1 & ~reset).named('wrReady_1');

    // Storage update: each entry follows its bank's write command. When
    // [reservedZero], entry 0 (x0) is never stored, otherwise it is a normal
    // entry.
    final firstEntry = reservedZero ? 1 : 0;
    final writes = [
      for (var entry = firstEntry; entry < numEntries; entry++)
        If(
          bankWrEn[entry % numBanks] &
              bankWrAddr[entry % numBanks].eq(Const(entry, width: addrWidth)),
          then: [storage[entry] < bankWrData[entry % numBanks]],
        ),
    ];
    Sequential(clk, [
      if (resetEntries)
        If(
          reset,
          then: [for (final reg in storage) reg < zeroData],
          orElse: writes,
        )
      else
        ...writes,
    ]);

    // Combinational reads with bypass. The youngest match wins: an accepted
    // write of this cycle (port 1 over port 0), then the youngest buffered
    // entry, then storage. x0 reads zero. Buffered entries are older writes,
    // so every mode reads them. Only write-first reads a write of this cycle.
    final storageRead = [
      for (var r = 0; r < rdAddrs.length; r++)
        Logic(name: 'storageRead_$r', width: dataWidth),
    ];
    Combinational([
      for (var r = 0; r < rdAddrs.length; r++)
        Case(
          rdAddrs[r],
          [
            for (var entry = firstEntry; entry < numEntries; entry++)
              CaseItem(Const(entry, width: addrWidth), [
                storageRead[r] < storage[entry],
              ]),
          ],
          defaultItem: [storageRead[r] < zeroData],
        ),
    ]);
    for (var r = 0; r < rdAddrs.length; r++) {
      Logic byHit = Const(0);
      Logic byVal = zeroData;
      for (var b = 0; b < numBanks; b++) {
        for (var i = 0; i < d; i++) {
          final sel = bufV[b][i] & bufA[b][i].eq(rdAddrs[r]);
          byHit = byHit | sel;
          byVal = mux(sel, bufD[b][i], byVal); // higher i (younger) wins
        }
      }
      Logic now = Const(0);
      for (var p = 0; p < numWritePorts; p++) {
        if (readDuringWrite == HarborReadDuringWrite.readFirst) break;
        final sel = (wrEns[p] & wrReadys[p] & wrAddrs[p].eq(rdAddrs[r])).named(
          'rfBufRdw_w${p}_r$r',
        );
        if (readDuringWrite == HarborReadDuringWrite.writeFirst) {
          byHit = byHit | sel;
          byVal = mux(sel, wrDatas[p], byVal);
        } else {
          now = now | sel;
        }
      }
      var read = mux(byHit, byVal, storageRead[r]);
      if (readDuringWrite == HarborReadDuringWrite.dontCare) {
        read = _collisionX(read, now);
      }
      // When [reservedZero], entry 0 reads zero, otherwise it is a normal entry.
      rdDatas[r] <=
          (reservedZero
              ? mux(rdAddrs[r].eq(Const(0, width: addrWidth)), zeroData, read)
              : read);
    }
  }
}
