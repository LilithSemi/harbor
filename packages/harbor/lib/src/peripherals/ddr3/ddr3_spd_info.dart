/// Read-only registers with the SPD results, for firmware.
library;

import 'package:rohd/rohd.dart';

import '../../bus/port/register_waist.dart';
import 'ddr3_bank_machine.dart' show ddr3Pick;

/// Registers of [Ddr3SpdInfo], by word offset.
enum Ddr3SpdInfoReg {
  status,
  geometry,
  sizeMb,
  mfgId,
  serial,
  part0,
  part1,
  part2,
  part3,
  part4,
}

/// The SPD results as read-only 32-bit words at byte offset 4 x
/// [Ddr3SpdInfoReg] index:
/// - `status` (0x00): [2:0] `spd_status` ([Ddr3SpdStatus]), [3] `spd_done`,
///   [7:4] `module_type`, SPD byte 3 bits 3:0 raw (0x2 UDIMM, 0x3 SO-DIMM).
///   It reads 0 until the SPD read gets byte 3.
/// - `geometry` (0x04): [7:0] column bits, [15:8] row bits, [19:16] ranks,
///   [23:20] bank bits, [31:24] device width in bits. These are the values
///   the controller runs with: from the SPD when it loaded, else the preset.
/// - `sizeMb` (0x08): [15:0] the size in MiB the controller runs with.
/// - `mfgId` (0x0C): [15:0] SPD bytes 117 and 118, the module maker.
/// - `serial` (0x10): SPD bytes 122 (bits 7:0) to 125.
/// - `part0` to `part4` (0x14 to 0x24): the part number, SPD bytes 128 to
///   145, byte 128 in bits 7:0 of `part0`. `part4` holds bytes 144 and 145
///   in bits 15:0.
///
/// The identity words are valid when `spd_done` is high and `spd_status`
/// is ok or unsupported. Firmware must use the smaller of the fitted module
/// size (`sizeMb`) and the memory size in the device tree. The top of the
/// DRAM window holds the register slaves, so the module bytes there are
/// not RAM. A write, or an address past 0x24 or not on a word,
/// answers with ERR. A read has no side effects.
class Ddr3SpdInfo extends Module {
  Ddr3SpdInfo(
    Logic clk,
    Logic reset, {
    required HarborRegisterWaist window,
    required Logic done,
    required Logic status,
    required Logic colWidth,
    required Logic rowWidth,
    required Logic ranks,
    required Logic sizeMb,
    required Logic deviceWidth,
    required Logic moduleType,
    required Logic mfgId,
    required Logic serial,
    required Logic part,
    super.name = 'ddr3_spd_info',
  }) : super(
         definitionName:
             'Ddr3SpdInfo_s${status.width}_c${colWidth.width}'
             '_r${rowWidth.width}_k${ranks.width}_z${sizeMb.width}'
             '_a${window.addressWidth}',
       ) {
    if (window.dataWidth != 32 || window.addressWidth < 6) {
      throw ArgumentError('the window needs 32-bit data and 6 address bits');
    }
    if (part.width != 144) {
      throw ArgumentError.value(part.width, 'part', 'not 18 bytes');
    }
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    done = addInput('done', done);
    status = addInput('status', status, width: status.width);
    colWidth = addInput('col_width', colWidth, width: colWidth.width);
    rowWidth = addInput('row_width', rowWidth, width: rowWidth.width);
    ranks = addInput('ranks', ranks, width: ranks.width);
    sizeMb = addInput('size_mb', sizeMb, width: sizeMb.width);
    deviceWidth = addInput('device_width', deviceWidth, width: 8);
    moduleType = addInput('module_type', moduleType, width: 4);
    mfgId = addInput('mfg_id', mfgId, width: 16);
    serial = addInput('serial', serial, width: 32);
    part = addInput('part', part, width: 144);
    final w = window.clone()
      ..connectIO(
        this,
        window,
        inputTags: {PairDirection.fromProvider},
        outputTags: {PairDirection.fromConsumer},
        uniquify: (n) => 'win_$n',
      );

    Logic word32(Logic v) => v.zeroExtend(32);
    final words = [
      [status.zeroExtend(3), done, moduleType].rconcat().zeroExtend(32),
      [
        colWidth.zeroExtend(8),
        rowWidth.zeroExtend(8),
        ranks.zeroExtend(4),
        Const(3, width: 4),
        deviceWidth,
      ].rconcat(),
      word32(sizeMb),
      word32(mfgId),
      serial,
      for (var k = 0; k < 4; k++) part.getRange(32 * k, 32 * k + 32),
      word32(part.getRange(128, 144)),
    ];
    final last = Ddr3SpdInfoReg.values.length - 1;
    final known =
        (w.addr.lte(Const(4 * last, width: w.addr.width)) &
                w.addr.getRange(0, 2).eq(0))
            .named('known');
    final index = w.addr.getRange(2, 6);
    final ackQ = Logic(name: 'ack_q');
    final errQ = Logic(name: 'err_q');
    final rdQ = Logic(name: 'rdata_q', width: 32);
    final take = (w.stb & ~ackQ).named('take');
    Sequential(clk, [
      If(
        reset,
        then: [ackQ < 0, errQ < 0, rdQ < 0],
        orElse: [
          ackQ < take,
          errQ < take & (w.we | ~known),
          rdQ < ddr3Pick(words, index),
        ],
      ),
    ]);
    w.ack <= ackQ;
    w.err <= errQ;
    w.rdata <= rdQ;
  }
}
