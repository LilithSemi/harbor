/// The seam between the DDR3 controller and its PHY. Signal names follow the
/// DFI convention. The groups and their timing come from what JESD79-3F needs
/// on the pins.
library;

import 'package:rohd/rohd.dart';

import '../../arith/fpu_config.dart' show harborStableDefinitionName;
import 'ddr3_config.dart';

int _bits(int n) => n <= 2 ? 1 : (n - 1).bitLength;

/// A definition name from [prefix] and [tail]. A long [tail] becomes a hash,
/// so the name of a generated file stays short.
String ddr3DefinitionName(String prefix, String tail) =>
    harborStableDefinitionName(prefix, [tail], maxLength: 150);

/// Shape of one controller to PHY seam, and what the PHY can do.
class Ddr3DfiConfig {
  /// tCK phases per controller clock, 4 or 8.
  final int ratio;

  final int ranks;

  /// The memory has a chip select pin. Without it the PHY makes no pad and
  /// gives a command of a slot with `dfi_cs_n` high as a NOP. [ranks] is 1.
  final bool chipSelect;
  final int banks;
  final int rowWidth;
  final int colWidth;

  /// DQ width in bits, a multiple of 8.
  final int dataWidth;

  /// The PHY can do write leveling (fly-by CK routing).
  final bool writeLeveling;

  /// The PHY has a write delay per lane (sel 0 and 1).
  final bool hasOdelay;

  /// The PHY has no write delay, and a `writeDqs` value moves the whole
  /// lane write in steps of half a tCK. Training sweeps it over the phases
  /// 0 and 1, plus a write latency of -1 to +1 tCK.
  final bool writePhase;

  /// With [writePhase]: the `writeDqs` taps of one half tCK step, the
  /// PHY `halfTaps`.
  final int writePhaseTaps;

  /// The PHY has a read delay per DQ bit, not only per lane. Read training
  /// steps each bit on its own only when this is set.
  final bool perBitRead;

  /// The PHY has a write delay per DQ bit, not only per lane. Write
  /// training steps each bit on its own only when this is set.
  final bool perBitWrite;

  /// The PHY takes `readDqBeat` requests: a read DQ delay with the capture
  /// beat of the bit.
  final bool readBeat;

  /// Steps of the read gate delay, 0 when the PHY has no gate delay.
  final int gateTaps;

  /// Phases from a WR command to its first `dfi_wrdata_en` phase, minus WL.
  /// The PHY puts write data on the pins as it gets it, so a positive value
  /// means the PHY delays the command group by this many slots.
  final int tphyWrlat;

  /// Slots, 0 or 1, that write data, `dfi_wrdata_en` and the mask come on
  /// the seam before the slot [tphyWrlat] gives. The PHY delays the write
  /// data of each lane by `wrdataLead + writeLat` slots, so with a lead of
  /// 1 a lane with `writeLat` -1 launches one tCK early. The controller
  /// never sets a `writeLat` that makes `wrdataLead + writeLat` below 0.
  /// Commands do not move.
  final int wrdataLead;

  /// Most phases from the first `dfi_rddata_en` phase of a read to its first
  /// `dfi_rddata_valid` phase.
  final int tphyRdlat;

  /// Width of a delay value on the delay port.
  final int delayWidth;

  /// Most controller cycles an update ack stays high.
  final int tUpdMax;

  /// Most controller cycles from `dfi_phyupd_req` to `dfi_phyupd_ack`.
  final int tPhyupdResp;

  /// Fewest slots from a RD or WR to a RD or WR of the other rank. A PHY
  /// that loads the delays of a rank between bursts can ask for more.
  final int rankGap;

  /// Slots the controller adds to the RD to WR spacing of CL + 7 - CWL,
  /// and to the WR to RD spacing of CWL + 6 - CL of the other rank, for a
  /// PHY that drives the bus for longer than the burst. WR to RD of the
  /// same rank is at least that and at least CWL + 4 + tWTR.
  final int rdWrGap;
  final int wrRdGap;

  /// Most controller cycles from `dfi_dly_req` to `dfi_dly_ack`. 0 means
  /// the PHY states no bound. [Ddr3Train] needs its `dlyTimeout` to be 8
  /// cycles above this.
  final int dlyAckMax;

  const Ddr3DfiConfig({
    this.ratio = 4,
    this.ranks = 1,
    this.chipSelect = true,
    this.banks = 8,
    required this.rowWidth,
    required this.colWidth,
    required this.dataWidth,
    this.writeLeveling = false,
    this.hasOdelay = false,
    this.writePhase = false,
    this.writePhaseTaps = 0,
    this.perBitRead = false,
    this.perBitWrite = false,
    this.readBeat = false,
    this.gateTaps = 0,
    this.tphyWrlat = 0,
    this.wrdataLead = 0,
    this.tphyRdlat = 8,
    this.delayWidth = 8,
    this.tUpdMax = 64,
    this.tPhyupdResp = 256,
    this.rankGap = 6,
    this.rdWrGap = 0,
    this.wrRdGap = 0,
    this.dlyAckMax = 0,
  });

  /// Seam for [c]. [wrdataLead] defaults to 1 with [writeLeveling], else 0.
  /// [tphyWrlat] defaults to the smallest legal value for that lead: 0 at
  /// 1:4, and at 1:8 3 plus the lead.
  factory Ddr3DfiConfig.fromConfig(
    HarborDdrConfig c, {
    int ratio = 4,
    bool writeLeveling = false,
    bool hasOdelay = false,
    bool writePhase = false,
    int writePhaseTaps = 0,
    bool perBitRead = false,
    bool perBitWrite = false,
    bool readBeat = false,
    int gateTaps = 0,
    int? tphyWrlat,
    int? wrdataLead,
    int tphyRdlat = 8,
    int delayWidth = 8,
    int tUpdMax = 64,
    int tPhyupdResp = 256,
    int rankGap = 6,
    int rdWrGap = 0,
    int wrRdGap = 0,
    int dlyAckMax = 0,
  }) => Ddr3DfiConfig(
    ratio: ratio,
    ranks: c.ranks,
    chipSelect: c.chipSelect,
    banks: c.banks,
    rowWidth: c.rowWidth,
    colWidth: c.colWidth,
    dataWidth: c.dataWidth,
    writeLeveling: writeLeveling,
    hasOdelay: hasOdelay,
    writePhase: writePhase,
    writePhaseTaps: writePhaseTaps,
    perBitRead: perBitRead,
    perBitWrite: perBitWrite,
    readBeat: readBeat,
    gateTaps: gateTaps,
    tphyWrlat:
        tphyWrlat ??
        _minTphyWrlat(ratio, wrdataLead ?? (writeLeveling ? 1 : 0)),
    wrdataLead: wrdataLead ?? (writeLeveling ? 1 : 0),
    tphyRdlat: tphyRdlat,
    delayWidth: delayWidth,
    tUpdMax: tUpdMax,
    tPhyupdResp: tPhyupdResp,
    rankGap: rankGap,
    rdWrGap: rdWrGap,
    wrRdGap: wrRdGap,
    dlyAckMax: dlyAckMax,
  );

  /// Smallest write latency, CWL 5 with AL 0.
  static const int minWl = 5;

  static int _minTphyWrlat(int ratio, int lead) {
    final t = ratio + lead - minWl;
    return t > 0 ? t : 0;
  }

  /// Byte lanes, one DQS each.
  int get lanes => dataWidth ~/ 8;

  int get bankWidth => (banks - 1).bitLength;

  /// Address pins: the row, and at least A12 for MRS, A10 and BC4.
  int get addressWidth => rowWidth > 13 ? rowWidth : 13;

  /// Width of a rank number.
  int get rankWidth => _bits(ranks);

  /// Width of a lane number.
  int get laneWidth => _bits(lanes);

  /// log2 of [ratio].
  int get ratioShift => ratio == 8 ? 3 : 2;

  /// Short tag for definition names. It covers every field.
  String get tag =>
      'x${ratio}_r${ranks}_b${banks}_rw${rowWidth}_cw${colWidth}'
      '_d${dataWidth}_wl${writeLeveling ? 1 : 0}_od${hasOdelay ? 1 : 0}'
      '_pr${perBitRead ? 1 : 0}_pw${perBitWrite ? 1 : 0}_g$gateTaps'
      '_tw${tphyWrlat}_wd${wrdataLead}_tr${tphyRdlat}_dl${delayWidth}'
      '_u${tUpdMax}_p${tPhyupdResp}_k${rankGap}_t${rdWrGap}_${wrRdGap}_a$dlyAckMax'
      '${writePhase ? '_wp$writePhaseTaps' : ''}${readBeat ? '_rb' : ''}'
      '${chipSelect ? '' : '_ncs'}';

  void validate() {
    if (writePhase && writePhaseTaps < 1) {
      throw ArgumentError.value(
        writePhaseTaps,
        'writePhaseTaps',
        'a write phase needs the taps of a half tCK step',
      );
    }
    if (ratio != 4 && ratio != 8) {
      throw ArgumentError.value(ratio, 'ratio', 'not 4 or 8');
    }
    if (dataWidth % 8 != 0 || dataWidth == 0 || dataWidth > 64) {
      throw ArgumentError.value(dataWidth, 'dataWidth');
    }
    if (ranks < 1 || ranks > 2) {
      throw ArgumentError.value(ranks, 'ranks', 'not 1 or 2');
    }
    if (!chipSelect && ranks != 1) {
      throw ArgumentError.value(
        ranks,
        'ranks',
        'a memory with no chip select has one rank',
      );
    }
    if (colWidth > 12) throw ArgumentError.value(colWidth, 'colWidth');
    if (wrdataLead < 0 || wrdataLead > 1) {
      throw ArgumentError.value(wrdataLead, 'wrdataLead', 'not 0 or 1');
    }
    // Write data starts in a later cycle than its WR, also for a WR on
    // phase 0 as training sends it.
    if (minWl + tphyWrlat - wrdataLead < ratio) {
      throw ArgumentError.value(
        tphyWrlat,
        'tphyWrlat',
        'below ${ratio + wrdataLead - minWl} at 1:$ratio with write data '
            'lead $wrdataLead',
      );
    }
    // Read data comes back in a later cycle than its read enable.
    if (tphyRdlat < ratio) {
      throw ArgumentError.value(tphyRdlat, 'tphyRdlat', 'below $ratio');
    }
    if (rankGap < 6) {
      throw ArgumentError.value(rankGap, 'rankGap', 'below tCCD plus 2');
    }
    if (rdWrGap < 0 || wrRdGap < 0) {
      throw ArgumentError('turnaround gaps must not be negative');
    }
    if (tUpdMax < 1 || tPhyupdResp < 1) {
      throw ArgumentError('update windows must be at least 1 cycle');
    }
  }
}

/// `dfi_dly_sel` values.
///
/// `writeLat` is whole tCK of write latency added to a lane, two's
/// complement, so a negative value writes earlier. A PHY with no write delay
/// acks it and does nothing.
///
/// `readDqBeat` sets the read DQ delay of a bit from value bits 4:0, as
/// `readDq` does, and the capture beat of the bit from bits 6:5: 0 follows
/// the delay, 1 is the beat of delay 0 and 2 is one beat after it. 3 gives
/// 2. Only a PHY with [Ddr3DfiConfig.readBeat] takes it.
enum Ddr3DlySel {
  writeDqs,
  writeDq,
  readDqs,
  readDq,
  readGate,
  writeLat,
  readDqBeat,
}

/// `dfi_dly_op` values.
enum Ddr3DlyOp { load, stepUp, stepDown }

/// `dfi_dly_bit` value for DM. 0 to 7 are DQ bits of the lane.
const int ddr3DlyBitDm = 8;

/// `dfi_dly_bit` value for DQS.
const int ddr3DlyBitDqs = 9;

/// Controller to PHY seam. The consumer is the controller, the provider is
/// the PHY. All signals are in the controller clock domain.
///
/// Per phase signals put phase 0 in the low bits. Phase `p` of controller
/// cycle `n` is tCK slot `n * ratio + p`. The PHY puts a slot on the pins in
/// order, with one fixed delay for the command group.
///
/// Command group, per phase: `dfi_cs_n`, `dfi_cke` and `dfi_odt` (one bit
/// per rank), `dfi_ras_n`, `dfi_cas_n`, `dfi_we_n`, `dfi_bank`,
/// `dfi_address`. `dfi_reset_n` is per cycle. CKE and ODT are levels in each
/// slot. Rank 1 address mirroring is done before the seam
/// (`Ddr3AddrMirror`).
///
/// Write data: each phase carries two beats in `dfi_wrdata` (beat 0 low) and
/// two DM masks in `dfi_wrdata_mask` (1 masks the byte). For a WR in slot
/// `s`, `dfi_wrdata_en` is high from slot `s + WL + tphyWrlat -
/// wrdataLead`, four slots for BL8 and two for BC4.
///
/// Read data: for a RD in slot `s`, the controller sets `dfi_rddata_en` from
/// slot `s + RL`, four slots for BL8 and two for BC4, with the rank in
/// `dfi_rddata_cs`. `dfi_rddata_valid` marks the data. It comes between
/// `RL + ratio` and `RL + tphyRdlat` slots after the RD, in command order,
/// with no back pressure.
///
/// Init: the controller holds `dfi_init_start` high from reset. The PHY sets
/// `dfi_init_complete` when its clocks and delays are ready. The controller
/// sends no command before that. `dfi_init_complete` can fall later, for
/// example when the PHY delay calibration stops, and the controller does not
/// look at it after init.
///
/// Updates: the controller raises `dfi_ctrlupd_req` only when no command,
/// no write data and no read data is in flight: every read has its
/// `dfi_rddata_valid` back. The bus stays idle for as long as the request is
/// high. The controller holds the request at least 2 cycles. When the PHY
/// answers with `dfi_ctrlupd_ack`, the request stays high until the ack
/// falls, and the ack stays high at most `tUpdMax` cycles. With no ack the
/// controller drops the request after its minimum hold. The PHY asks with
/// `dfi_phyupd_req`. The controller drains the bus in the same way and then
/// answers with `dfi_phyupd_ack` in at most `tPhyupdResp` cycles, and holds
/// the ack until the request falls, at most `tUpdMax` cycles. While
/// `dfi_ctrlupd_req` or `dfi_phyupd_ack` is high the controller sends no
/// command and no data.
///
/// Write leveling: `dfi_wrlvl_en` makes the PHY drive DQS for leveling. A
/// one cycle `dfi_wrlvl_strobe` sends one DQS pulse. Later the PHY pulses
/// `dfi_wrlvl_resp_valid` for one cycle with the DQ sample of each lane in
/// `dfi_wrlvl_resp`.
///
/// Write data lead: the controller puts write data, `dfi_wrdata_en` and the
/// mask on the seam `wrdataLead` slots before the slot that `tphyWrlat`
/// gives, and the PHY delays the data of each lane by `wrdataLead +
/// writeLat` slots. On a build with write leveling the lead is 1, so a lane
/// with `writeLat` -1 launches one tCK early. Commands do not move.
///
/// Gate training: with `dfi_rdlvl_gate_en` high the PHY opens the read gate
/// on each read and sets `dfi_rdlvl_resp` for each lane that saw a full
/// preamble and burst, valid with `dfi_rddata_valid`.
///
/// Delay port: the controller holds `dfi_dly_req` with `dfi_dly_rank`,
/// `dfi_dly_lane`, `dfi_dly_bit`, `dfi_dly_sel` ([Ddr3DlySel]), `dfi_dly_op`
/// ([Ddr3DlyOp]) and `dfi_dly_value` until the PHY pulses `dfi_dly_ack`,
/// then drops the request for at least one cycle. At ack the new delay is in
/// effect. A PHY without that delay acks at once and changes nothing. Every
/// wait on an ack in the controller has a timeout.
///
/// Every sel is per rank: a PHY with one delay per pin loads the delays of
/// the rank on each rank change.
class Ddr3Dfi extends PairInterface {
  final Ddr3DfiConfig config;

  Ddr3Dfi(this.config)
    : super(
        portsFromConsumer: [
          Logic.port('dfi_reset_n'),
          Logic.port('dfi_cke', config.ranks * config.ratio),
          Logic.port('dfi_cs_n', config.ranks * config.ratio),
          Logic.port('dfi_odt', config.ranks * config.ratio),
          Logic.port('dfi_ras_n', config.ratio),
          Logic.port('dfi_cas_n', config.ratio),
          Logic.port('dfi_we_n', config.ratio),
          Logic.port('dfi_bank', config.bankWidth * config.ratio),
          Logic.port('dfi_address', config.addressWidth * config.ratio),
          Logic.port('dfi_wrdata_en', config.ratio),
          Logic.port('dfi_wrdata', 2 * config.dataWidth * config.ratio),
          Logic.port('dfi_wrdata_mask', 2 * config.lanes * config.ratio),
          Logic.port('dfi_rddata_en', config.ratio),
          Logic.port('dfi_rddata_cs', config.rankWidth * config.ratio),
          Logic.port('dfi_init_start'),
          Logic.port('dfi_ctrlupd_req'),
          Logic.port('dfi_phyupd_ack'),
          Logic.port('dfi_wrlvl_en'),
          Logic.port('dfi_wrlvl_strobe'),
          Logic.port('dfi_rdlvl_gate_en'),
          Logic.port('dfi_dly_req'),
          Logic.port('dfi_dly_rank', config.rankWidth),
          Logic.port('dfi_dly_lane', config.laneWidth),
          Logic.port('dfi_dly_bit', 4),
          Logic.port('dfi_dly_sel', 3),
          Logic.port('dfi_dly_op', 2),
          Logic.port('dfi_dly_value', config.delayWidth),
        ],
        portsFromProvider: [
          Logic.port('dfi_rddata', 2 * config.dataWidth * config.ratio),
          Logic.port('dfi_rddata_valid', config.ratio),
          Logic.port('dfi_init_complete'),
          Logic.port('dfi_ctrlupd_ack'),
          Logic.port('dfi_phyupd_req'),
          Logic.port('dfi_wrlvl_resp', config.lanes),
          Logic.port('dfi_wrlvl_resp_valid'),
          Logic.port('dfi_rdlvl_resp', config.lanes),
          Logic.port('dfi_dly_ack'),
        ],
      ) {
    config.validate();
  }

  Logic get resetN => port('dfi_reset_n');
  Logic get cke => port('dfi_cke');
  Logic get csN => port('dfi_cs_n');
  Logic get odt => port('dfi_odt');
  Logic get rasN => port('dfi_ras_n');
  Logic get casN => port('dfi_cas_n');
  Logic get weN => port('dfi_we_n');
  Logic get bank => port('dfi_bank');
  Logic get address => port('dfi_address');
  Logic get wrdataEn => port('dfi_wrdata_en');
  Logic get wrdata => port('dfi_wrdata');
  Logic get wrdataMask => port('dfi_wrdata_mask');
  Logic get rddataEn => port('dfi_rddata_en');
  Logic get rddataCs => port('dfi_rddata_cs');
  Logic get initStart => port('dfi_init_start');
  Logic get ctrlupdReq => port('dfi_ctrlupd_req');
  Logic get phyupdAck => port('dfi_phyupd_ack');
  Logic get wrlvlEn => port('dfi_wrlvl_en');
  Logic get wrlvlStrobe => port('dfi_wrlvl_strobe');
  Logic get rdlvlGateEn => port('dfi_rdlvl_gate_en');
  Logic get dlyReq => port('dfi_dly_req');
  Logic get dlyRank => port('dfi_dly_rank');
  Logic get dlyLane => port('dfi_dly_lane');
  Logic get dlyBit => port('dfi_dly_bit');
  Logic get dlySel => port('dfi_dly_sel');
  Logic get dlyOp => port('dfi_dly_op');
  Logic get dlyValue => port('dfi_dly_value');
  Logic get rddata => port('dfi_rddata');
  Logic get rddataValid => port('dfi_rddata_valid');
  Logic get initComplete => port('dfi_init_complete');
  Logic get ctrlupdAck => port('dfi_ctrlupd_ack');
  Logic get phyupdReq => port('dfi_phyupd_req');
  Logic get wrlvlResp => port('dfi_wrlvl_resp');
  Logic get wrlvlRespValid => port('dfi_wrlvl_resp_valid');
  Logic get rdlvlResp => port('dfi_rdlvl_resp');
  Logic get dlyAck => port('dfi_dly_ack');

  @override
  Ddr3Dfi clone() => Ddr3Dfi(config);
}

/// Rank 1 address mirroring at the DFI command output (JESD21-C Annex K,
/// SPD byte 63 bit 0). In each phase where rank 1 is selected and rank 0 is
/// not, A3/A4, A5/A6, A7/A8 and BA0/BA1 swap when `mirror` is high. A
/// command to both ranks passes unchanged, so only commands that do not use
/// those bits may go to both ranks.
class Ddr3AddrMirror extends Module {
  final Ddr3DfiConfig config;

  Logic get bankOut => output('bank_out');
  Logic get addressOut => output('address_out');

  Ddr3AddrMirror({
    required Logic csN,
    required Logic bank,
    required Logic address,
    required Logic mirror,
    required this.config,
    super.name = 'ddr3_addr_mirror',
  }) : super(definitionName: 'Ddr3AddrMirror_${config.tag}') {
    final c = config;
    csN = addInput('cs_n', csN, width: c.ranks * c.ratio);
    bank = addInput('bank', bank, width: c.bankWidth * c.ratio);
    address = addInput('address', address, width: c.addressWidth * c.ratio);
    mirror = addInput('mirror', mirror);
    final bw = c.bankWidth;
    final aw = c.addressWidth;
    final banks = <Logic>[];
    final addrs = <Logic>[];
    for (var p = 0; p < c.ratio; p++) {
      final b = bank.getRange(p * bw, (p + 1) * bw);
      final a = address.getRange(p * aw, (p + 1) * aw);
      if (c.ranks < 2) {
        banks.add(b);
        addrs.add(a);
        continue;
      }
      final swap = (mirror & ~csN[p * c.ranks + 1] & csN[p * c.ranks]).named(
        'swap_p$p',
      );
      final bm = [b[1], b[0], if (bw > 2) b.getRange(2)].rconcat();
      final am = [
        a.getRange(0, 3),
        a[4],
        a[3],
        a[6],
        a[5],
        a[8],
        a[7],
        a.getRange(9),
      ].rconcat();
      banks.add(mux(swap, bm, b));
      addrs.add(mux(swap, am, a));
    }
    addOutput('bank_out', width: bw * c.ratio) <= banks.rconcat();
    addOutput('address_out', width: aw * c.ratio) <= addrs.rconcat();
  }
}
