/// The seam between the DDR3 controller and its PHY. Signal names follow the
/// DFI convention. The groups and their timing come from what JESD79-3F needs
/// on the pins.
library;

import 'package:rohd/rohd.dart';

import 'ddr3_config.dart';

/// Shape of one controller to PHY seam.
class Ddr3DfiConfig {
  /// tCK phases per controller clock, 4 or 8.
  final int ratio;

  final int ranks;
  final int banks;
  final int rowWidth;
  final int colWidth;

  /// DQ width in bits, a multiple of 8.
  final int dataWidth;

  /// The PHY can do write leveling (fly-by CK routing).
  final bool writeLeveling;

  /// The PHY has an output delay per lane.
  final bool odelay;

  /// Phases from a WR command to its first `dfi_wrdata_en` phase, minus WL.
  /// A PHY with equal command and write data paths has 0.
  final int tphyWrlat;

  /// Phases from the first `dfi_rddata_en` phase to its first
  /// `dfi_rddata_valid` phase.
  final int tphyRdlat;

  /// Width of a delay value on the training load port.
  final int delayWidth;

  const Ddr3DfiConfig({
    this.ratio = 4,
    this.ranks = 1,
    this.banks = 8,
    required this.rowWidth,
    required this.colWidth,
    required this.dataWidth,
    this.writeLeveling = false,
    this.odelay = false,
    this.tphyWrlat = 0,
    this.tphyRdlat = 8,
    this.delayWidth = 8,
  });

  factory Ddr3DfiConfig.fromConfig(
    HarborDdrConfig c, {
    int ratio = 4,
    bool writeLeveling = false,
    bool odelay = false,
    int tphyWrlat = 0,
    int tphyRdlat = 8,
    int delayWidth = 8,
  }) => Ddr3DfiConfig(
    ratio: ratio,
    ranks: c.ranks,
    banks: c.banks,
    rowWidth: c.rowWidth,
    colWidth: c.colWidth,
    dataWidth: c.dataWidth,
    writeLeveling: writeLeveling,
    odelay: odelay,
    tphyWrlat: tphyWrlat,
    tphyRdlat: tphyRdlat,
    delayWidth: delayWidth,
  );

  /// Byte lanes, one DQS each.
  int get lanes => dataWidth ~/ 8;

  int get bankWidth => (banks - 1).bitLength;

  /// Address pins: the row, and at least A12 for MRS, A10 and BC4.
  int get addressWidth => rowWidth > 13 ? rowWidth : 13;

  /// log2 of [ratio].
  int get ratioShift => ratio == 8 ? 3 : 2;

  /// Short tag for definition names.
  String get tag =>
      'x${ratio}_r${ranks}_b${banks}_a${addressWidth}_d$dataWidth'
      '${writeLeveling ? '_wl' : ''}${odelay ? '_od' : ''}_dl$delayWidth';

  void validate() {
    if (ratio != 4 && ratio != 8) {
      throw ArgumentError.value(ratio, 'ratio', 'not 4 or 8');
    }
    if (dataWidth % 8 != 0 || dataWidth == 0 || dataWidth > 64) {
      throw ArgumentError.value(dataWidth, 'dataWidth');
    }
    if (ranks < 1 || ranks > 2) {
      throw ArgumentError.value(ranks, 'ranks', 'not 1 or 2');
    }
    if (colWidth > 12) throw ArgumentError.value(colWidth, 'colWidth');
    if (tphyRdlat < 1) throw ArgumentError.value(tphyRdlat, 'tphyRdlat');
  }
}

/// Controller to PHY seam. The consumer is the controller, the provider is
/// the PHY. All signals are in the controller clock domain.
///
/// Per phase signals pack phase 0 in the low bits. Phase `p` of controller
/// cycle `n` is tCK slot `n * ratio + p`. The PHY puts a slot on the pins in
/// order, with one fixed delay for the command group.
///
/// Command group, per phase: `dfi_cs_n` and `dfi_cke` and `dfi_odt` (one bit
/// per rank), `dfi_ras_n`, `dfi_cas_n`, `dfi_we_n`, `dfi_bank`, `dfi_address`.
/// `dfi_reset_n` is per cycle. CKE and ODT hold their value in each slot,
/// they are levels and not commands.
///
/// Write data: each phase carries two beats in `dfi_wrdata` (beat 0 low) and
/// two DM masks in `dfi_wrdata_mask` (1 masks the byte). For a WR in slot
/// `s`, `dfi_wrdata_en` is high in slots `s + WL + tphyWrlat` and on, four
/// slots for BL8 and two for BC4.
///
/// Read data: for a RD in slot `s`, the controller sets `dfi_rddata_en` in
/// slots `s + RL` and on, four for BL8 and two for BC4. The PHY returns the
/// data with `dfi_rddata_valid` in the same count of slots from
/// `s + RL + tphyRdlat`. The PHY has no back pressure.
///
/// Init: the controller holds `dfi_init_start` high from reset. The PHY
/// sets `dfi_init_complete` when its clocks and delays are ready. The
/// controller sends no command before that.
///
/// Training: `dfi_wrlvl_en` puts the PHY in write leveling, so it drives DQS
/// and samples DQ. A one cycle `dfi_wrlvl_strobe` sends one DQS pulse.
/// `dfi_wrlvl_resp` holds the DQ sample of each lane from the last pulse.
/// `dfi_rdlvl_gate_en` makes the PHY open the read gate on each read for the
/// gate search. `dfi_dly_load` loads `dfi_dly_value` into the delay of each
/// lane with its bit set. `dfi_dly_sel` picks the delay: 0 write DQS, 1 write
/// DQ, 2 read DQS or DQ, 3 read gate.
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
          Logic.port('dfi_init_start'),
          Logic.port('dfi_wrlvl_en'),
          Logic.port('dfi_wrlvl_strobe'),
          Logic.port('dfi_rdlvl_gate_en'),
          Logic.port('dfi_dly_load', config.lanes),
          Logic.port('dfi_dly_sel', 2),
          Logic.port('dfi_dly_value', config.delayWidth),
        ],
        portsFromProvider: [
          Logic.port('dfi_rddata', 2 * config.dataWidth * config.ratio),
          Logic.port('dfi_rddata_valid', config.ratio),
          Logic.port('dfi_init_complete'),
          Logic.port('dfi_wrlvl_resp', config.lanes),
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
  Logic get initStart => port('dfi_init_start');
  Logic get wrlvlEn => port('dfi_wrlvl_en');
  Logic get wrlvlStrobe => port('dfi_wrlvl_strobe');
  Logic get rdlvlGateEn => port('dfi_rdlvl_gate_en');
  Logic get dlyLoad => port('dfi_dly_load');
  Logic get dlySel => port('dfi_dly_sel');
  Logic get dlyValue => port('dfi_dly_value');
  Logic get rddata => port('dfi_rddata');
  Logic get rddataValid => port('dfi_rddata_valid');
  Logic get initComplete => port('dfi_init_complete');
  Logic get wrlvlResp => port('dfi_wrlvl_resp');

  @override
  Ddr3Dfi clone() => Ddr3Dfi(config);
}
