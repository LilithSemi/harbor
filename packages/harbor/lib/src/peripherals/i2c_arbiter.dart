import 'dart:math' as math;

import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../video/adv7511_initializer.dart' show HarborOpenDrainPad;

/// Shares one open drain I2C bus between [masterCount] masters.
///
/// A master sets `m<i>_request` before its first START and clears it after
/// its last STOP. The arbiter gives `m<i>_grant` to one master at a time,
/// and master 0 has the highest priority. A grant stays until its request
/// goes low. Then the bus stays free for [busFreeCycles] before the next
/// grant. Only the master with the grant reaches the lines.
///
/// Each master reads the lines on `scl_in` and `sda_in`, and does its own
/// synchronization. The line drive goes through one flop, so each edge of a
/// master gets to the pad one clock late.
///
/// With [pads], the module owns the `scl` and `sda` pads and the
/// `mux_reset_n` output, which holds a PCA9548 in reset while `reset` is
/// high. Without [pads], `bus_scl_oe` and `bus_sda_oe` pull the lines low
/// and `bus_scl_in` and `bus_sda_in` read them.
///
/// `status` bits: 3:0 owner, 7 a master has the grant, 15:8 the masters
/// that request and have no grant.
class HarborI2cArbiter extends BridgeModule {
  /// The number of masters, 1 to 8.
  final int masterCount;

  /// Clock of the arbiter in Hz.
  final int clockFrequency;

  /// Clocks between the release of a grant and the next grant. The default
  /// is the 4.7 us bus free time of standard mode.
  final int busFreeCycles;

  final bool pads;

  static int _freeCycles(int hz) =>
      math.max(1, (hz * 47 + 9999999) ~/ 10000000);

  Logic grantOf(int i) => output('m${i}_grant');
  Logic get sclIn => output('scl_in');
  Logic get sdaIn => output('sda_in');
  Logic get status => output('status');

  HarborI2cArbiter({
    required this.masterCount,
    required this.clockFrequency,
    int? busFreeCycles,
    this.pads = true,
    String name = 'i2c_arbiter',
  }) : busFreeCycles = busFreeCycles ?? _freeCycles(clockFrequency),
       super(
         'HarborI2cArbiter_${masterCount}_'
         '${busFreeCycles ?? _freeCycles(clockFrequency)}${pads ? '' : '_np'}',
         name: name,
       ) {
    if (masterCount < 1 || masterCount > 8) {
      throw ArgumentError.value(masterCount, 'masterCount', 'must be 1 to 8');
    }
    if (clockFrequency <= 0) {
      throw ArgumentError.value(clockFrequency, 'clockFrequency');
    }
    if (this.busFreeCycles < 1) {
      throw ArgumentError.value(busFreeCycles, 'busFreeCycles');
    }
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    for (var i = 0; i < masterCount; i++) {
      createPort('m${i}_request', PortDirection.input);
      createPort('m${i}_scl_oe', PortDirection.input);
      createPort('m${i}_sda_oe', PortDirection.input);
      addOutput('m${i}_grant');
    }
    addOutput('scl_in');
    addOutput('sda_in');
    addOutput('status', width: 16);

    final clk = input('clk');
    final reset = input('reset');
    final n = masterCount;
    final req = [for (var i = 0; i < n; i++) input('m${i}_request')].rconcat();
    final grant = Logic(name: 'grant', width: n);
    final gapW = this.busFreeCycles.bitLength;
    final gap = Logic(name: 'gap', width: gapW);
    final driveScl = Logic(name: 'drive_scl');
    final driveSda = Logic(name: 'drive_sda');
    final muxReset = Logic(name: 'mux_reset_reg');

    final pick = [
      for (var i = 0; i < n; i++)
        i == 0 ? req[0] : req[i] & ~req.getRange(0, i).or(),
    ].rconcat();
    final held = (grant & req).or();
    final active = grant.or();

    Logic anyOf(String port) => <Logic>[
      for (var i = 0; i < n; i++) grant[i] & input('m${i}_$port'),
    ].reduce((a, b) => a | b);

    Sequential(
      clk,
      reset: reset,
      resetValues: {grant: 0, gap: 0, driveScl: 0, driveSda: 0, muxReset: 0},
      [
        muxReset < 1,
        If(
          active,
          then: [
            If(
              ~held,
              then: [
                grant < 0,
                gap < Const(this.busFreeCycles, width: gapW),
              ],
            ),
          ],
          orElse: [
            If(gap.neq(0), then: [gap < gap - 1], orElse: [grant < pick]),
          ],
        ),
        driveScl < anyOf('scl_oe'),
        driveSda < anyOf('sda_oe'),
      ],
    );

    for (var i = 0; i < n; i++) {
      output('m${i}_grant') <= grant[i];
    }
    final owner = <Logic>[
      for (var i = 0; i < n; i++)
        mux(grant[i], Const(i, width: 4), Const(0, width: 4)),
    ].reduce((a, b) => a | b);
    status <=
        [
          owner,
          Const(0, width: 3),
          active,
          (req & ~grant).zeroExtend(8),
        ].rconcat();

    if (pads) {
      createPort('scl', PortDirection.inOut);
      createPort('sda', PortDirection.inOut);
      addOutput('mux_reset_n') <= muxReset;
      final scl = inOut('scl');
      final sda = inOut('sda');
      HarborOpenDrainPad(oe: driveScl, pad: scl, name: 'scl_pad');
      HarborOpenDrainPad(oe: driveSda, pad: sda, name: 'sda_pad');
      sclIn <= scl;
      sdaIn <= sda;
    } else {
      createPort('bus_scl_in', PortDirection.input);
      createPort('bus_sda_in', PortDirection.input);
      addOutput('bus_scl_oe') <= driveScl;
      addOutput('bus_sda_oe') <= driveSda;
      sclIn <= input('bus_scl_in');
      sdaIn <= input('bus_sda_in');
    }
  }
}
