import 'dart:async';

import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../blackbox/ecp5/ecp5.dart';
import '../blackbox/ice40/ice40.dart';
import '../blackbox/xilinx/xilinx.dart';
import '../memory/zero_init.dart';
import '../pdk/analog_block.dart';
import '../pdk/pdk_provider.dart';
import '../soc/target.dart';

/// A single port memory with plain ports, for every target.
///
/// Ports: `clk`, `addr`, `wrData`, `wrMask` (one bit per lane of
/// [laneWidth] bits), `write`, `read` and `rdData`. A read gives `rdData` on
/// the next cycle, and `rdData` keeps that word until the next read. A write
/// changes only the lanes that `wrMask` selects. An address past [words]
/// reads 0 and drops the write. A read and a write in the same cycle is an
/// error in simulation.
///
/// A [HarborSimTarget] gets a [HarborSramSimArray] leaf. A
/// [HarborFpgaTarget] gets the block RAM of its vendor, with the read as its
/// clock enable. The Cyclone IV M9K has no read enable, so yosys holds the
/// read in soft logic. A [HarborAsicTarget] with SRAM macros tiles the
/// macros of its PDK, see [asicSramMacroRows]. Other targets get a
/// [HarborSramModel].
///
/// The iCE40 SPRAM gives X on DATAOUT after a write, so a capture register
/// keeps rdData, as for a Sky130 macro. It adds no cycle.
///
/// A Sky130 macro gives dout0 on the falling clock edge (the falling_edge arc
/// of 0.383 to 0.529 ns in sky130_sram_2kbyte_1rw1r_32x512_8_TT_1p8V_25C.lib),
/// and rdData passes it through on the cycle after the read. So the paths
/// from dout0 to the capture register and to the consumer get half a period.
class HarborSramCore extends BridgeModule {
  /// The target the memory is built for, or null for a [HarborSramModel].
  final HarborDeviceTarget? target;

  /// Words of storage.
  final int words;

  /// Bits per word.
  final int dataWidth;

  /// Bits per `wrMask` bit.
  final int laneWidth;

  /// Width of the `addr` port.
  int get addrWidth => words > 1 ? (words - 1).bitLength : 1;

  /// Bits of the `wrMask` port.
  int get lanes => dataWidth ~/ laneWidth;

  HarborSramCore(
    this.target, {
    required this.words,
    required this.dataWidth,
    this.laneWidth = 8,
    String? name,
  }) : super(
         _definitionName(words, dataWidth, laneWidth, target),
         name: name ?? 'sram_core',
       ) {
    if (words < 1) {
      throw ArgumentError.value(words, 'words', 'must be 1 or more');
    }
    if (laneWidth < 1 || dataWidth < 1 || dataWidth % laneWidth != 0) {
      throw ArgumentError.value(
        dataWidth,
        'dataWidth',
        'must be a multiple of laneWidth $laneWidth',
      );
    }
    createPort('clk', PortDirection.input);
    createPort('addr', PortDirection.input, width: addrWidth);
    createPort('wrData', PortDirection.input, width: dataWidth);
    createPort('wrMask', PortDirection.input, width: lanes);
    createPort('write', PortDirection.input);
    createPort('read', PortDirection.input);
    addOutput('rdData', width: dataWidth);

    final target = this.target;
    if (target is HarborSimTarget) {
      _buildSimArray();
      return;
    }
    _checkOneAccess();
    if (target is HarborFpgaTarget) {
      _buildBram(target);
    } else if (target case HarborAsicTarget(
      :final provider,
    ) when provider.hasSramMacro) {
      _buildMacros(provider);
    } else {
      _buildModel();
    }
  }

  static String _definitionName(
    int words,
    int dataWidth,
    int laneWidth,
    HarborDeviceTarget? target,
  ) {
    final store = switch (target) {
      null => 'generic',
      HarborFpgaTarget(:final vendor) => vendor.name,
      _ => target.name.replaceAll(RegExp('[^A-Za-z0-9]'), '_'),
    };
    return 'HarborSramCore_${words}x${dataWidth}_l${laneWidth}_$store';
  }

  /// The PDK SRAM macro rows that hold [words] words of [width] bits on
  /// [pdk], from address 0 up. A row is the macros side by side across one
  /// word.
  ///
  /// Only shapes that write one lane of [laneWidth] bits with no read come
  /// in: macros with a width that is a multiple of the lane, and with no
  /// write mask or a mask bit of one lane or less. The rows use the shape
  /// with the fewest macros, then the fewest unused bits. The words after
  /// the last full row use the same rule on the shapes that are not deeper.
  /// Each row starts at a multiple of its depth, so the high address bits
  /// select it.
  static List<HarborSramMacroShape> asicSramMacroRows(
    PdkProvider pdk,
    int words,
    int width, {
    int laneWidth = 8,
  }) {
    bool laneWrite(HarborSramMacroShape s) {
      if (s.width % laneWidth != 0 || s.words & (s.words - 1) != 0) {
        return false;
      }
      final macro = pdk.sramMacro(words: s.words, width: s.width)!;
      final grain = macro.pinMapping.containsKey('writeMask')
          ? macro.params['writeMaskBits']!
          : s.width;
      return laneWidth % grain == 0;
    }

    final shapes = pdk.sramMacroShapes.where(laneWrite).toList();
    if (shapes.isEmpty) {
      throw ArgumentError(
        'The SRAM needs a macro that writes one lane of $laneWidth bits, and '
        'the ${pdk.name} PDK has none in ${pdk.sramMacroShapes.join(', ')}.',
      );
    }
    final main = HarborSramMacroShape.fewest(shapes, words, width);
    final rows = [for (var i = 0; i < words ~/ main.words; i++) main];
    final rest = words % main.words;
    if (rest > 0) {
      final tail = HarborSramMacroShape.fewest(
        shapes.where((s) => s.words <= main.words),
        rest,
        width,
      );
      rows.addAll([
        for (var i = 0; i < (rest + tail.words - 1) ~/ tail.words; i++) tail,
      ]);
    }
    return rows;
  }

  void _checkOneAccess() {
    final write = input('write');
    final read = input('read');
    input('clk').posedge.listen((_) {
      final w = write.previousValue ?? write.value;
      final r = read.previousValue ?? read.value;
      if (w == LogicValue.one && r == LogicValue.one) {
        Simulator.throwException(
          Exception('$name: a read and a write in the same cycle'),
          StackTrace.current,
        );
      }
    });
  }

  void _buildSimArray() {
    final array = addSubModule(
      HarborSramSimArray(
        words: words,
        dataWidth: dataWidth,
        laneWidth: laneWidth,
        name: '${name}_array',
      ),
    );
    for (final port in ['clk', 'addr', 'wrData', 'wrMask', 'write', 'read']) {
      array.input(port).srcConnection! <= input(port);
    }
    output('rdData') <= array.output('rdData');
  }

  void _buildModel() {
    output('rdData') <=
        HarborSramModel(
          clk: input('clk'),
          addr: input('addr'),
          wrData: input('wrData'),
          wrMask: input('wrMask'),
          write: input('write'),
          read: input('read'),
          words: words,
          laneWidth: laneWidth,
          name: '${name}_model',
        ).rdData;
  }

  void _buildMacros(PdkProvider pdk) {
    if (pdk.sramMacroShapes.isEmpty) {
      throw ArgumentError(
        'The ${pdk.name} PDK has SRAM macros but lists no sramMacroShapes, so '
        'the SRAM cannot tile them.',
      );
    }
    final clk = input('clk');
    final addr = input('addr');
    final wrMask = input('wrMask');
    final write = input('write');
    final read = input('read');
    final inRange = words < (1 << addrWidth) ? addr.lt(words) : Const(1);
    final access = ((read | write) & inRange).named('sram_access');

    final shapes = asicSramMacroRows(
      pdk,
      words,
      dataWidth,
      laneWidth: laneWidth,
    );
    final holds = shapes.every(
      (s) => pdk.sramHoldsOutput(words: s.words, width: s.width),
    );
    final rowSel = <Logic>[];
    final rowData = <Logic>[];
    var start = 0;
    for (var r = 0; r < shapes.length; r++) {
      final shape = shapes[r];
      final macro = pdk.sramMacro(words: shape.words, width: shape.width)!;
      String pin(String name) => macro.pinMapping[name] ?? name;
      final localBits = (shape.words - 1).bitLength;
      final local = addrWidth >= localBits
          ? addr.getRange(0, localBits)
          : addr.zeroExtend(localBits);
      final selected =
          (addrWidth > localBits
                  ? addr.getRange(localBits).eq(start >> localBits)
                  : Const(1))
              .named('sram_row${r}_sel');
      rowSel.add(selected);
      start += shape.words;
      final rowAccess = (access & selected).named('sram_row${r}_access');

      final cols = (dataWidth + shape.width - 1) ~/ shape.width;
      final data = input('wrData').zeroExtend(cols * shape.width);
      final grain = macro.params['writeMaskBits'] ?? shape.width;
      final slices = <Logic>[];
      for (var c = 0; c < cols; c++) {
        Logic lane(int bit) {
          final l = (c * shape.width + bit) ~/ laneWidth;
          return l < lanes ? wrMask[l] : Const(0);
        }

        final colWrite =
            write &
            [
              for (var bit = 0; bit < shape.width; bit += laneWidth) lane(bit),
            ].rconcat().or();
        final m = addSubModule(
          HarborPdkSramMacro(
            macro: macro,
            addrWidth: localBits,
            dataWidth: shape.width,
            holdsOutput: pdk.sramHoldsOutput(
              words: shape.words,
              width: shape.width,
            ),
            name: 'sram_${r}_$c',
          ),
        );
        void drive(String name, Logic value) =>
            m.input(pin(name)).srcConnection! <= value;
        drive('clk', clk);
        drive('addr', local);
        drive('dataIn', data.getRange(c * shape.width, (c + 1) * shape.width));
        drive(
          'chipSelect',
          macro.level('chipSelect', rowAccess & (read | colWrite)),
        );
        drive('writeEnable', macro.level('writeEnable', rowAccess & colWrite));
        if (macro.pinMapping.containsKey('writeMask')) {
          drive(
            'writeMask',
            macro.level(
              'writeMask',
              [
                for (var bit = shape.width - grain; bit >= 0; bit -= grain)
                  lane(bit),
              ].concat(),
            ),
          );
        }
        // The second port only reads, so it stays deselected.
        if (macro.pinMapping.containsKey('chipSelect1')) {
          drive('chipSelect1', macro.level('chipSelect1', Const(0)));
          drive('clk1', clk);
          drive('addr1', Const(0, width: localBits));
        }
        slices.add(m.output(pin('dataOut')));
      }
      rowData.add(slices.rconcat().getRange(0, dataWidth));
    }

    // The hit and the row change only on a read, so the output of a macro
    // that holds its word stays on rdData.
    final readHit = Logic(name: 'sram_read_hit');
    Sequential(clk, [
      If(read, then: [readHit < inRange]),
    ]);
    var out = rowData.last;
    if (rowData.length > 1) {
      final rowBits = (rowData.length - 1).bitLength;
      Logic row = Const(rowData.length - 1, width: rowBits);
      for (var r = rowData.length - 2; r >= 0; r--) {
        row = mux(rowSel[r], Const(r, width: rowBits), row);
      }
      final readRow = Logic(name: 'sram_read_row', width: rowBits);
      Sequential(clk, [
        If(read & inRange, then: [readRow < row]),
      ]);
      for (var r = rowData.length - 2; r >= 0; r--) {
        out = mux(readRow.eq(r), rowData[r], out);
      }
    }
    out = mux(readHit, out, Const(0, width: dataWidth)).named('sram_port');
    output('rdData') <= (holds ? out : _capture(out));
  }

  // The memory output is valid only on the cycle after a read. That cycle
  // passes it through and a register keeps it for the cycles after.
  Logic _capture(Logic out) {
    final fresh = Logic(name: 'sram_fresh');
    final held = Logic(name: 'sram_held', width: dataWidth);
    Sequential(input('clk'), [
      fresh < input('read'),
      If(fresh, then: [held < out]),
    ]);
    return mux(fresh, out, held);
  }

  void _buildBram(HarborFpgaTarget target) {
    // Each vendor makes its own choice, so a new vendor does not get the
    // cell of another family.
    switch (target.vendor) {
      case HarborFpgaVendor.ecp5:
        _buildEcp5Bram();
      case HarborFpgaVendor.ice40:
        _buildIce40Spram();
      case HarborFpgaVendor.vivado:
      case HarborFpgaVendor.openXc7:
        _buildXilinxBram();
      case HarborFpgaVendor.cyclone4:
        _buildM9k(target);
    }
  }

  Logic get _inRange => words < (1 << addrWidth)
      ? input('addr').lt(words).named('sram_in_range')
      : Const(1);

  // The mask bit of the lane that holds byte [b], or 0 past the word.
  Logic _byteMask(int b) =>
      b * 8 < dataWidth ? input('wrMask')[b * 8 ~/ laneWidth] : Const(0);

  void _needByteLanes(String cell) {
    if (laneWidth % 8 != 0) {
      throw ArgumentError.value(
        laneWidth,
        'laneWidth',
        'must be a multiple of 8 for the $cell write enables',
      );
    }
  }

  void _checkBlocks(String cell, int blocks, int max, String where) {
    if (blocks > max) {
      throw ArgumentError(
        'HarborSramCore of $words x $dataWidth needs $blocks $cell blocks, '
        'past the $max $where. Put a memory this big off chip or make it '
        'smaller.',
      );
    }
  }

  // The address bits above a bank of [bankWords] words, or null for one bank.
  Logic? _bankSelect(int bankWords, int banks) {
    if (banks == 1) return null;
    final lo = (bankWords - 1).bitLength;
    return input('addr').getRange(lo, lo + (banks - 1).bitLength);
  }

  Logic _bankEnable(Logic? select, int bank, Logic inRange) =>
      select == null ? inRange : select.eq(bank) & inRange;

  // A bank keeps its output while its enable is low, so the bank and the hit
  // of the last read select rdData.
  Logic _readOut(List<Logic> banks, Logic? select, Logic inRange) {
    final clk = input('clk');
    final read = input('read');
    var level = banks;
    if (select != null) {
      final readBank = Logic(name: 'sram_read_bank', width: select.width);
      Sequential(clk, [
        If(read & inRange, then: [readBank < select]),
      ]);
      level = [
        for (var d = 0; d < 1 << select.width; d++)
          d < banks.length ? banks[d] : banks.first,
      ];
      for (var bit = 0; bit < select.width; bit++) {
        level = [
          for (var d = 0; d < level.length; d += 2)
            mux(readBank[bit], level[d + 1], level[d]),
        ];
      }
    }
    var out = level.single;
    if (words < 1 << addrWidth) {
      final readHit = Logic(name: 'sram_read_hit');
      Sequential(clk, [
        If(read, then: [readHit < inRange]),
      ]);
      out = mux(readHit, out, Const(0, width: dataWidth));
    }
    return out.named('sram_port');
  }

  // RAMB36E1 in x36 mode, 1024 words of 32 bits, with one WEA bit per byte.
  // ENARDEN is high only for a read, or for a write to a byte of the block.
  // WRITE_MODE_A NO_CHANGE keeps DOADO through a write (UG473, table 1-4).
  void _buildXilinxBram() {
    _needByteLanes('RAMB36E1');
    const bankWords = 1024;
    final widthBlocks = (dataWidth + 31) ~/ 32;
    final banks = (words + bankWords - 1) ~/ bankWords;
    _checkBlocks('RAMB36E1', widthBlocks * banks, 64, 'this builder places');
    final clk = input('clk');
    final addr = input('addr');
    final read = input('read');
    final inRange = _inRange;
    final select = _bankSelect(bankWords, banks);
    // The x36 word index is ADDRARDADDR[14:5]. Bit 15 is the cascade bit.
    final local = [
      Const(0),
      addr.getRange(0, addrWidth < 10 ? addrWidth : 10).zeroExtend(10),
      Const(0, width: 5),
    ].concat();
    final bankData = <Logic>[];
    for (var d = 0; d < banks; d++) {
      final bank = _bankEnable(select, d, inRange).named('bram_bank$d');
      final write = input('write') & bank;
      final slices = <Logic>[];
      for (var w = 0; w < widthBlocks; w++) {
        final lo = w * 32;
        final hi = lo + 32 < dataWidth ? lo + 32 : dataWidth;
        final bytes = [for (var b = 0; b < 4; b++) _byteMask(lo ~/ 8 + b)];
        final we = [for (var b = 3; b >= 0; b--) write & bytes[b]].concat();
        final bram = addSubModule(
          XilinxRamb36e1(writeModeA: 'NO_CHANGE', name: 'bram_${d}_$w'),
        );
        void drive(String pin, Logic value) =>
            bram.input(pin).srcConnection! <= value;
        drive('CLKARDCLK', clk);
        drive('ENARDEN', (bank & read | we.or()).named('bram_${d}_${w}_en'));
        drive('ADDRARDADDR', local);
        drive('DIADI', input('wrData').getRange(lo, hi).zeroExtend(32));
        drive('DIPADIP', Const(0, width: 4));
        drive('WEA', we);
        drive('REGCEAREGCE', Const(0));
        drive('RSTRAMARSTRAM', Const(0));
        // Port B is unused.
        drive('CLKBWRCLK', clk);
        drive('ENBWREN', Const(0));
        drive('WEBWE', Const(0, width: 8));
        drive('ADDRBWRADDR', Const(0, width: 16));
        drive('DIBDI', Const(0, width: 32));
        drive('DIPBDIP', Const(0, width: 4));
        drive('REGCEB', Const(0));
        drive('RSTRAMB', Const(0));
        slices.add(bram.output('DOADO').getRange(0, hi - lo));
      }
      bankData.add(slices.rconcat());
    }
    output('rdData') <= _readOut(bankData, select, inRange);
  }

  // DP16KD in x9 mode, 2048 words of 8 bits, one block per byte, because the
  // x18 mode has no byte enables. The word index is AD[13:3]. CEA is high
  // only for a read, or for a write of that byte. With REGMODE NOREG and
  // WRITEMODE NORMAL, DOA holds while CEA is low and through a write
  // (FPGA-TN-02204, the Ecp5Dp16kd sim body).
  void _buildEcp5Bram() {
    _needByteLanes('DP16KD');
    const bankWords = 2048;
    final bytes = dataWidth ~/ 8;
    final banks = (words + bankWords - 1) ~/ bankWords;
    _checkBlocks('DP16KD', bytes * banks, 64, 'this builder places');
    final clk = input('clk');
    final addr = input('addr');
    final read = input('read');
    final inRange = _inRange;
    final select = _bankSelect(bankWords, banks);
    final local = [
      addr.getRange(0, addrWidth < 11 ? addrWidth : 11).zeroExtend(11),
      Const(0, width: 3),
    ].concat();
    final bankData = <Logic>[];
    for (var d = 0; d < banks; d++) {
      final bank = _bankEnable(select, d, inRange).named('bram_bank$d');
      final parts = <Logic>[];
      for (var b = 0; b < bytes; b++) {
        final we = (input('write') & bank & _byteMask(b)).named(
          'bram_${d}_${b}_we',
        );
        final bram = Ecp5Dp16kd(
          name: 'bram_${d}_$b',
          dataWidthA: 9,
          dataWidthB: 9,
          clkA: clk,
          ceA: (bank & read | we).named('bram_${d}_${b}_ce'),
          oceA: Const(0),
          rstA: Const(0),
          adA: local,
          diA: input('wrData').getRange(b * 8, b * 8 + 8).zeroExtend(9),
          weA: we,
          clkB: clk,
          ceB: Const(0),
          weB: Const(0),
          oceB: Const(0),
          rstB: Const(0),
          adB: Const(0, width: 14),
          diB: Const(0, width: 9),
        );
        parts.add(bram.doA.getRange(0, 8));
      }
      bankData.add(parts.rconcat());
    }
    output('rdData') <= _readOut(bankData, select, inRange);
  }

  // SB_SPRAM256KA, 16384 words of 16 bits, with one MASKWREN bit per nibble.
  // CHIPSELECT is high only for an access. DATAOUT holds while CHIPSELECT is
  // low but is X after a write (yosys techlibs/ice40/cells_sim.v), so a
  // capture register keeps rdData. The up5k has 4 SPRAM blocks.
  void _buildIce40Spram() {
    _needByteLanes('SB_SPRAM256KA');
    const bankWords = 16384;
    final widthBlocks = (dataWidth + 15) ~/ 16;
    final banks = (words + bankWords - 1) ~/ bankWords;
    _checkBlocks('SB_SPRAM256KA', widthBlocks * banks, 4, 'of an up5k');
    final clk = input('clk');
    final addr = input('addr');
    final write = input('write');
    final inRange = _inRange;
    final select = _bankSelect(bankWords, banks);
    final local = addrWidth >= 14 ? addr.getRange(0, 14) : addr.zeroExtend(14);
    final bankData = <Logic>[];
    for (var d = 0; d < banks; d++) {
      final bank = _bankEnable(select, d, inRange).named('spram_bank$d');
      final cs = (bank & (input('read') | write)).named('spram_${d}_cs');
      final slices = <Logic>[];
      for (var w = 0; w < widthBlocks; w++) {
        final lo = w * 16;
        final hi = lo + 16 < dataWidth ? lo + 16 : dataWidth;
        final spram = addSubModule(Ice40SbSpram256ka(name: 'spram_${d}_$w'));
        void drive(String pin, Logic value) =>
            spram.input(pin).srcConnection! <= value;
        drive('CLOCK', clk);
        drive('CHIPSELECT', cs);
        drive('STANDBY', Const(0));
        drive('SLEEP', Const(0));
        drive('POWEROFF', Const(1));
        drive('ADDRESS', local);
        drive('DATAIN', input('wrData').getRange(lo, hi).zeroExtend(16));
        drive('WREN', write);
        drive(
          'MASKWREN',
          [for (var n = 3; n >= 0; n--) _byteMask((lo + n * 4) ~/ 8)].concat(),
        );
        slices.add(spram.output('DATAOUT').getRange(0, hi - lo));
      }
      bankData.add(slices.rconcat());
    }
    output('rdData') <= _capture(_readOut(bankData, select, inRange));
  }

  // One inferred memory per lane, so each lane has its own write enable. The
  // M9K read port of the nextpnr-cyclone m9k.txt has no read enable, so
  // yosys memory_libmap makes the read hold, and the addr < words guard, in
  // soft logic next to the block.
  void _buildM9k(HarborFpgaTarget target) {
    const m9kWords = 1024;
    final blocks =
        lanes * ((laneWidth + 8) ~/ 9) * ((words + m9kWords - 1) ~/ m9kWords);
    _checkBlocks(
      'M9K',
      blocks,
      target.cyclone4M9kBlocks,
      'of an ${target.device.toUpperCase()}',
    );
    output('rdData') <=
        [
          for (var l = 0; l < lanes; l++)
            HarborSramModel(
              clk: input('clk'),
              addr: input('addr'),
              wrData: input(
                'wrData',
              ).getRange(l * laneWidth, (l + 1) * laneWidth),
              wrMask: input('wrMask')[l],
              write: input('write'),
              read: input('read'),
              words: words,
              laneWidth: laneWidth,
              name: 'm9k_lane$l',
            ).rdData,
        ].rconcat();
  }
}

/// PDK SRAM macro instantiated as a blackbox leaf, with the pins and their
/// polarity from the [AnalogBlock] of the PDK.
class HarborPdkSramMacro extends BridgeModule {
  /// Port 0 keeps its read data until the next read. When false, the sim
  /// body gives X on port 0 after each clock with no read, as the PDK model
  /// does.
  final bool holdsOutput;

  HarborPdkSramMacro({
    required AnalogBlock macro,
    required int addrWidth,
    required int dataWidth,
    required this.holdsOutput,
    String? name,
  }) : super(
         macro.properties['name'] ?? 'sram_macro',
         name: name,
         isSystemVerilogLeaf: true,
       ) {
    final map = macro.pinMapping;
    String pin(String name) => map[name] ?? name;
    final maskBits = macro.params['writeMaskBits'] ?? dataWidth;
    for (final (name, width) in [
      ('clk', 1),
      ('addr', addrWidth),
      ('dataIn', dataWidth),
      ('writeEnable', 1),
      ('chipSelect', 1),
      if (map.containsKey('writeMask')) ('writeMask', dataWidth ~/ maskBits),
      if (map.containsKey('chipSelect1')) ...[
        ('clk1', 1),
        ('addr1', addrWidth),
        ('chipSelect1', 1),
      ],
    ]) {
      createPort(pin(name), PortDirection.input, width: width);
    }
    createPort(pin('dataOut'), PortDirection.output, width: dataWidth);
    if (map.containsKey('dataOut1')) {
      createPort(pin('dataOut1'), PortDirection.output, width: dataWidth);
    }

    // A behavioral body for simulation only. Synthesis keeps the leaf. Port 0
    // reads into a register and writes the masked bits, with the pin
    // polarity of the PDK. The words are in a list, so a large tile runs fast.
    final words = 1 << addrWidth;
    final addr = input(pin('addr'));
    final din = input(pin('dataIn'));
    final dout = output(pin('dataOut'));
    final cs = macro.level('chipSelect', input(pin('chipSelect')));
    final we = macro.level('writeEnable', input(pin('writeEnable')));
    final mask = map.containsKey('writeMask')
        ? [
            for (var b = dataWidth - 1; b >= 0; b--)
              macro.level('writeMask', input(pin('writeMask')))[b ~/ maskBits],
          ].concat()
        : Const(1, width: dataWidth, fill: true);
    final unknown = LogicValue.filled(dataWidth, LogicValue.x);
    final mem = List<LogicValue>.filled(words, unknown);
    LogicValue at(Logic s) => s.previousValue ?? s.value;
    void later(Logic port, LogicValue value) => unawaited(
      Simulator.clkStable.first
          .then((_) => port.put(value))
          .catchError((_) {}, test: (e) => e is StateError),
    );
    dout.put(unknown);
    input(pin('clk')).posedge.listen((_) {
      final a = at(addr);
      if (at(cs) != LogicValue.one) {
        if (!holdsOutput) later(dout, unknown);
        return;
      }
      if (at(we) == LogicValue.one) {
        if (a.isValid) {
          final m = at(mask);
          mem[a.toInt()] = (mem[a.toInt()] & ~m) | (at(din) & m);
        }
        if (!holdsOutput) later(dout, unknown);
        return;
      }
      later(dout, a.isValid ? mem[a.toInt()] : unknown);
    });

    // Port 1 reads on its own clock. Like the PDK model, the data is X after
    // a clock edge with no read, so a user must keep the word in a register.
    if (!map.containsKey('dataOut1')) return;
    final addr1 = input(pin('addr1'));
    final cs1 = macro.level('chipSelect1', input(pin('chipSelect1')));
    final dout1 = output(pin('dataOut1'))..put(unknown);
    input(pin('clk1')).posedge.listen((_) {
      final a = at(addr1);
      later(
        dout1,
        at(cs1) == LogicValue.one && a.isValid ? mem[a.toInt()] : unknown,
      );
    });
  }
}

/// The behavioral memory behind [HarborSramCore] under a Verilator target.
///
/// A leaf: it has no ROHD body, only the SystemVerilog one below, because a
/// word-per-register array does not scale to the sizes a simulation wants to
/// model. Sized modules get sized definition names, so two different memories
/// cannot collide on one emitted file.
class HarborSramSimArray extends BridgeModule with HarborSimLeaf {
  /// Words of storage.
  final int words;

  /// Bits per word.
  final int dataWidth;

  /// Bits per `wrMask` bit.
  final int laneWidth;

  /// Width of the `addr` port.
  int get addrWidth => words > 1 ? (words - 1).bitLength : 1;

  HarborSramSimArray({
    required this.words,
    required this.dataWidth,
    this.laneWidth = 8,
    String? name,
  }) : super(
         'HarborSramSimArray_${words}x${dataWidth}_l$laneWidth',
         name: name ?? 'sram_array',
         isSystemVerilogLeaf: true,
       ) {
    createPort('clk', PortDirection.input);
    createPort('addr', PortDirection.input, width: addrWidth);
    createPort('wrData', PortDirection.input, width: dataWidth);
    createPort('wrMask', PortDirection.input, width: dataWidth ~/ laneWidth);
    createPort('write', PortDirection.input);
    createPort('read', PortDirection.input);
    addOutput('rdData', width: dataWidth);
  }

  @override
  String get simRtl => _sramRtl(
    definitionName,
    words: words,
    dataWidth: dataWidth,
    laneWidth: laneWidth,
    sim: true,
  );
}

/// The model behind [HarborSramCore] on a target with no memory of its own,
/// and the body of each Cyclone IV M9K lane.
///
/// The ROHD body keeps the words in a list, so a large memory builds and
/// runs fast. A word that no write filled reads X. The emitted
/// SystemVerilog is the block RAM inference template.
class HarborSramModel extends Module with SystemVerilog {
  /// Words of storage.
  final int words;

  /// Bits per word.
  final int dataWidth;

  /// Bits per `wrMask` bit.
  final int laneWidth;

  /// Registered read data.
  Logic get rdData => output('rdData');

  HarborSramModel({
    required Logic clk,
    required Logic addr,
    required Logic wrData,
    required Logic wrMask,
    required Logic write,
    required Logic read,
    required this.words,
    required this.laneWidth,
    String? name,
  }) : dataWidth = wrData.width,
       super(
         name: name ?? 'sram_model',
         definitionName: 'HarborSramModel_${words}x${wrData.width}_l$laneWidth',
         reserveDefinitionName: true,
       ) {
    clk = addInput('clk', clk);
    addr = addInput('addr', addr, width: addr.width);
    wrData = addInput('wrData', wrData, width: dataWidth);
    wrMask = addInput('wrMask', wrMask, width: wrMask.width);
    write = addInput('write', write);
    read = addInput('read', read);
    final rd = addOutput('rdData', width: dataWidth);

    final unknown = LogicValue.filled(dataWidth, LogicValue.x);
    final zero = LogicValue.filled(dataWidth, LogicValue.zero);
    final mem = List<LogicValue>.filled(words, unknown);
    rd.put(unknown);
    LogicValue at(Logic s) => s.previousValue ?? s.value;
    clk.posedge.listen((_) {
      final a = at(addr);
      final hit = a.isValid && a.toInt() < words;
      if (at(write) == LogicValue.one && hit) {
        final mask = at(wrMask);
        final data = at(wrData);
        final old = mem[a.toInt()];
        mem[a.toInt()] = LogicValue.of([
          for (var l = 0; l < mask.width; l++)
            (mask[l] == LogicValue.one ? data : old).getRange(
              l * laneWidth,
              (l + 1) * laneWidth,
            ),
        ]);
      }
      if (at(read) != LogicValue.one) return;
      final next = hit ? mem[a.toInt()] : (a.isValid ? zero : unknown);
      unawaited(
        Simulator.clkStable.first
            .then((_) => rd.put(next))
            .catchError((_) {}, test: (e) => e is StateError),
      );
    });
  }

  @override
  String? definitionVerilog(String definitionType) => _sramRtl(
    definitionType,
    words: words,
    dataWidth: dataWidth,
    laneWidth: laneWidth,
    sim: false,
  );
}

// A registered read that holds until the next read, with per lane writes.
// The sim body also starts at 0 and reports a read and a write together.
String _sramRtl(
  String definition, {
  required int words,
  required int dataWidth,
  required int laneWidth,
  required bool sim,
}) {
  final addrWidth = words > 1 ? (words - 1).bitLength : 1;
  final lanes = dataWidth ~/ laneWidth;
  final full = words == 1 << addrWidth;
  final write = full ? 'write' : 'write && addr < $words';
  final read = full ? 'mem[addr]' : "addr < $words ? mem[addr] : '0";
  final init = sim
      ? '  initial begin\n${harborZeroInitLoops(words)}  end\n'
      : '';
  final check = sim
      ? '    if (write && read) \$error("%m: a read and a write in the same '
            'cycle");\n'
      : '';
  return '''
module $definition (
  input  logic clk,
  input  logic [${addrWidth - 1}:0] addr,
  input  logic [${dataWidth - 1}:0] wrData,
  input  logic [${lanes - 1}:0] wrMask,
  input  logic write,
  input  logic read,
  output logic [${dataWidth - 1}:0] rdData
);
  logic [${dataWidth - 1}:0] mem [0:${words - 1}];
$init  always_ff @(posedge clk) begin
$check    if ($write) begin
      for (int b = 0; b < $lanes; b++) begin
        if (wrMask[b]) mem[addr][b*$laneWidth +: $laneWidth] <= wrData[b*$laneWidth +: $laneWidth];
      end
    end
    if (read) rdData <= $read;
  end
endmodule
''';
}
