import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../blackbox/cyclone4/cyclone4.dart';
import '../peripherals/jtag_uart.dart';
import '../soc/target.dart';
import 'debug_transport.dart';
import 'jtag_bscan_tunnel.dart';

/// Sampled front end of the Cyclone IV config JTAG atom. It runs on the
/// system clock, so no logic made clock is needed.
///
/// Every atom level passes through a 2-flop synchronizer. A one cycle
/// `rise` pulse marks each synchronized TCK rising edge. A mirror of the
/// outer TAP follows `jtms` at each pulse, and `state` is the state that the
/// hard TAP has at that edge, so `tdi` is valid in a pulse where `state` is
/// Shift-DR. The USER1 tunnel and the JTAG UART both use these events.
///
/// The mirror leaves Test-Logic-Reset only after the power-on reset `por`
/// ends. It returns there through five TMS ones or `jrstn`, so a run-time
/// system reset does not move it. Without a reset term, yosys recodes the
/// state as a one-hot FSM with no legal power-up code, and the mirror
/// never leaves "no state".
///
/// The system clock must be at least [JtagBscanTunnel.minSampledClockHz].
class JtagCycloneFrontEnd extends Module {
  Logic get rise => output('rise');

  /// A one cycle pulse at each synchronized TCK falling edge.
  Logic get fall => output('fall');

  /// The outer TAP state before the update at the pulse.
  Logic get state => output('state');
  Logic get tms => output('tms_s');
  Logic get tdi => output('tdi_s');

  /// The `shiftuser` level. It can change at the TCK rising edge, so a pulse
  /// can see the old or the new value.
  Logic get shift => output('shift_s');

  /// High while the TAP holds the USER1 instruction.
  Logic get usr1 => output('usr1_s');
  Logic get rstn => output('rstn_s');

  JtagCycloneFrontEnd({super.name = 'jtag_front_end'})
    : super(definitionName: 'JtagCycloneFrontEnd') {
    final clk = addInput('clk', Logic());
    final jtck = addInput('jtck', Logic());
    final jtms = addInput('jtms', Logic());
    final jtdi = addInput('jtdi', Logic());
    final jshift = addInput('jshift', Logic());
    final jce1 = addInput('jce1', Logic());
    final jrstn = addInput('jrstn', Logic());
    final por = addInput('por', Logic());

    final riseOut = addOutput('rise');
    final fallOut = addOutput('fall');
    final stateOut = addOutput('state', width: 4);
    final tmsOut = addOutput('tms_s');
    final tdiOut = addOutput('tdi_s');
    final shiftOut = addOutput('shift_s');
    final usr1Out = addOutput('usr1_s');
    final rstnOut = addOutput('rstn_s');

    // Bit 0 catches metastability, bit 1 is the level that the logic uses.
    final jtckSync = Logic(name: 'jtck_sync', width: 2);
    final jtdiSync = Logic(name: 'jtdi_sync', width: 2);
    final jshiftSync = Logic(name: 'jshift_sync', width: 2);
    final jce1Sync = Logic(name: 'jce1_sync', width: 2);
    final jrstnSync = Logic(name: 'jrstn_sync', width: 2);
    final porSync = Logic(name: 'por_sync', width: 2);
    final jtmsSync = Logic(name: 'jtms_sync', width: 2);
    final jtckPrev = Logic(name: 'jtck_prev');
    final jtckS = jtckSync[1];
    final rstnS = (jrstnSync[1] & ~porSync[1]).named('mirror_rstn');

    Sequential(clk, [
      jtckSync < [jtckSync[0], jtck].concat(),
      jtdiSync < [jtdiSync[0], jtdi].concat(),
      jshiftSync < [jshiftSync[0], jshift].concat(),
      jce1Sync < [jce1Sync[0], jce1].concat(),
      jrstnSync < [jrstnSync[0], jrstn].concat(),
      porSync < [porSync[0], por].concat(),
      jtmsSync < [jtmsSync[0], jtms].concat(),
      jtckPrev < jtckS,
    ]);

    final jtckRise = (jtckS & ~jtckPrev).named('jtck_rise');
    final tapState = Logic(name: 'outer_tap_state', width: 4);
    final tapNext = jtagTapNext(tapState, jtmsSync[1]);
    Sequential(clk, [
      If(
        ~rstnS,
        then: [tapState < Const(jtagTapTlr, width: 4)],
        orElse: [
          If(jtckRise, then: [tapState < tapNext]),
        ],
      ),
    ]);

    riseOut <= jtckRise;
    fallOut <= (~jtckS & jtckPrev).named('jtck_fall');
    stateOut <= tapState;
    tmsOut <= jtmsSync[1];
    tdiOut <= jtdiSync[1];
    shiftOut <= jshiftSync[1];
    usr1Out <= jce1Sync[1];
    rstnOut <= rstnS;
  }
}

/// Connects the front end [fe] to the ports of [tunnel] and [uart]. Either one
/// can be null. Returns the `tdouser` level for the atom: the tunnel answers
/// when USER1 is selected, and the UART answers for any other user register.
/// A flop on the TCK falling edge drives it. The hard TAP has no TDO stage on
/// the user path, so this flop gives the 1149.1 skew to the host.
Logic connectCycloneFrontEnd(
  JtagCycloneFrontEnd fe, {
  JtagBscanTunnel? tunnel,
  HarborJtagUart? uart,
}) {
  if (tunnel != null) {
    if (!tunnel.sharedFrontEnd) {
      throw ArgumentError(
        'The tunnel needs sharedFrontEnd to use a shared front end.',
      );
    }
    for (final (port, level) in [
      ('fe_rise', fe.rise),
      ('fe_state', fe.state),
      ('fe_tdi', fe.tdi),
      ('fe_usr1', fe.usr1),
      ('fe_rstn', fe.rstn),
    ]) {
      tunnel.input(port).srcConnection! <= level;
    }
  }
  if (uart != null) {
    for (final (port, level) in [
      ('fe_rise', fe.rise),
      ('fe_state', fe.state),
      ('fe_tms', fe.tms),
      ('fe_tdi', fe.tdi),
      ('fe_shift', fe.shift),
      ('fe_usr1', fe.usr1),
    ]) {
      uart.input(port).srcConnection! <= level;
    }
  }
  final Logic tdo1 = tunnel?.output('jtdo1') ?? Const(0);
  final Logic tdo0 = uart?.output('jtag_tdo') ?? Const(0);
  final tdouser = Logic(name: 'tdouser_fall');
  Sequential(fe.input('clk').srcConnection!, [
    If(fe.fall, then: [tdouser < mux<Logic>(fe.usr1, tdo1, tdo0)]),
  ]);
  return tdouser;
}

/// Creates the one `cycloneive_jtag` atom of a Cyclone IV design with a
/// shared front end and connects [tunnel] (USER1) and [uart] (USER0) to it.
/// Either one can be null. [tunnel] must be made with `sharedFrontEnd`.
///
/// [clk] belongs to the domain of [tunnel] and [uart]. That domain must run
/// at [tunnelClockHz], which must be at least
/// [JtagBscanTunnel.minSampledClockHz]. [powerOnReset] resets the TAP mirror
/// of the front end. It must come from the power-on reset of the SoC and not
/// from a run-time reset, and a constant throws. The atom is returned so that
/// the caller can add it to a hierarchy.
BridgeModule connectCycloneJtag(
  HarborFpgaTarget target, {
  required Logic clk,
  required int tunnelClockHz,
  required Logic powerOnReset,
  JtagBscanTunnel? tunnel,
  HarborJtagUart? uart,
}) {
  if (target.vendor != HarborFpgaVendor.cyclone4) {
    throw UnsupportedError('Cyclone IV only for now.');
  }
  checkSampledClock(tunnelClockHz);
  checkPowerOnReset(powerOnReset);
  final jtag = Cyclone4Jtag();
  final fe = JtagCycloneFrontEnd();
  fe.input('clk').srcConnection! <= clk;
  fe.input('jtms').srcConnection! <= jtag.output('tmsutap');
  fe.input('jtck').srcConnection! <= jtag.output('tckutap');
  fe.input('jtdi').srcConnection! <= jtag.output('tdiutap');
  fe.input('jshift').srcConnection! <= jtag.output('shiftuser');
  fe.input('jce1').srcConnection! <= jtag.output('usr1user');
  fe.input('jrstn').srcConnection! <= Const(1);
  fe.input('por').srcConnection! <= powerOnReset;
  jtag.input('tdouser').srcConnection! <=
      connectCycloneFrontEnd(fe, tunnel: tunnel, uart: uart);
  return jtag;
}
