/// A block with Xilinx 7-series delay lines that can use the IDELAYCTRL of
/// a `HarborSoC` in place of its own.
///
/// When [idelayRefMhz] is not null, the block has the output [rstPort], the
/// IDELAYCTRL RST that it needs, and the input [rdyPort] when it reads RDY.
/// Its delay lines are in the IODELAY_GROUP [group].
abstract interface class HarborIdelayCtrlUser {
  /// Output with the IDELAYCTRL RST that the block needs.
  static const rstPort = 'idelayctrl_rst';

  /// Input for the IDELAYCTRL RDY.
  static const rdyPort = 'idelayctrl_rdy';

  /// The flop on REFCLK in the SoC top that drives [rdyPort] of every user.
  static const rdyFlop = 'idelayctrl_rdy_r';

  /// IODELAY_GROUP of the SoC IDELAYCTRL and of the delay lines of its users.
  static const group = 'harbor_iodelay';

  /// The IDELAYCTRL reference in MHz that the delay taps expect, or null
  /// when the block uses no IDELAYCTRL from outside.
  int? get idelayRefMhz;

  /// The block builds its own IDELAYCTRL.
  bool get ownIdelayCtrl;

  /// LOC of the IDELAYCTRL, such as `IDELAYCTRL_X1Y0`, or null for none.
  String? get idelayLoc;
}
