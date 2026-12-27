import 'package:rohd/rohd.dart';

import '../clock/cdc.dart' show harborMarkSync;
import '../soc/target.dart';

import 'tmds_encoder.dart';
import 'tmds_serializer.dart';

/// TMDS backend for DVI/HDMI: turns parallel RGB plus HSYNC/VSYNC/DE into the
/// four serialized GPDI lanes.
///
/// Output-source agnostic, so it serves both the test-pattern [DviOutput] and a
/// framebuffer display controller. TMDS-encodes the three channels (channel 0
/// carries HSYNC/VSYNC during blanking per DVI), adds the fixed TMDS clock
/// channel, and serializes all four.
///
/// Needs [pixelClk] (the pixel clock) and [shiftClk] at 5x, each with its own
/// synchronized reset. [gpdi] is `{clk, red, green, blue}` from MSB: bit 3 is
/// the clock channel, bits 2..0 are TMDS data channels 2..0.
///
/// [hdmiMode], [hdmiAux] and [hdmiCtl] make an HDMI transmitter, for example
/// from [HdmiFramer]. [hdmiMode] has the [TmdsEncoder] mode of channel n in
/// bits 2n+1..2n, [hdmiAux] its TERC4 data in bits 4n+3..4n. [hdmiCtl] is
/// CTL3..CTL0, the control bits of channels 1 and 2. With these inputs at
/// 0 the lanes are the same as DVI.
class DviTransmitter extends Module {
  /// Four serialized TMDS lanes: bit3 clock, bit2 red, bit1 green, bit0 blue.
  Logic get gpdi => output('gpdi');

  /// The four complement lanes, in the same order as [gpdi]. Present only on a
  /// target that drives its own complements ([TmdsSerializer.needsComplement]).
  Logic get gpdiN => output('gpdi_n');

  /// The 10-bit symbols of channels 0, 1 and 2 before the serializers.
  late final List<Logic> symbols;

  DviTransmitter({
    required Logic pixelClk,
    required Logic shiftClk,
    required Logic pixelReset,
    required Logic shiftReset,
    required Logic de,
    required Logic hsync,
    required Logic vsync,
    required Logic red,
    required Logic green,
    required Logic blue,
    required HarborDeviceTarget target,
    Logic? hdmiMode,
    Logic? hdmiAux,
    Logic? hdmiCtl,
    super.name = 'dvi_transmitter',
  }) : super(
         definitionName:
             'DviTransmitter${hdmiMode == null ? '' : '_hdmi'}'
             '_${TmdsSerializer.targetTag(target)}',
       ) {
    final hdmi = hdmiMode != null;
    if (hdmi != (hdmiAux != null) || hdmi != (hdmiCtl != null)) {
      throw ArgumentError('give hdmiMode, hdmiAux and hdmiCtl together');
    }
    pixelClk = addInput('pixel_clk', pixelClk);
    shiftClk = addInput('shift_clk', shiftClk);
    pixelReset = addInput('pixel_reset', pixelReset);
    shiftReset = addInput('shift_reset', shiftReset);
    de = addInput('de', de);
    hsync = addInput('hsync', hsync);
    vsync = addInput('vsync', vsync);
    red = addInput('red', red, width: 8);
    green = addInput('green', green, width: 8);
    blue = addInput('blue', blue, width: 8);
    if (hdmi) {
      hdmiMode = addInput('hdmi_mode', hdmiMode, width: 6);
      hdmiAux = addInput('hdmi_aux', hdmiAux!, width: 12);
      hdmiCtl = addInput('hdmi_ctl', hdmiCtl!, width: 4);
    }
    addOutput('gpdi', width: 4);
    final complement = TmdsSerializer.needsComplement(target);
    if (complement) {
      addOutput('gpdi_n', width: 4);
    }

    Logic encode(Logic data, Logic ctrl, int n) => TmdsEncoder(
      clk: pixelClk,
      reset: pixelReset,
      de: de,
      data: data,
      ctrl: ctrl,
      mode: hdmiMode?.getRange(2 * n, 2 * n + 2),
      aux: hdmiAux?.getRange(4 * n, 4 * n + 4),
    ).q;

    // Channel 0 carries the sync signals during blanking ({c1, c0} = {vsync,
    // hsync}). Channels 1 and 2 carry CTL1..CTL0 and CTL3..CTL2, 0 for DVI.
    final sym0 = encode(blue, [vsync, hsync].concat(), 0);
    final sym1 = encode(
      green,
      hdmiCtl?.getRange(0, 2) ?? Const(0, width: 2),
      1,
    );
    final sym2 = encode(red, hdmiCtl?.getRange(2, 4) ?? Const(0, width: 2), 2);
    symbols = [sym0, sym1, sym2];

    // The shift reset can come from a far corner of the chip (the PLL lock and
    // the reset pin). Three flops let the placer cover that distance in short
    // hops at the shift clock rate.
    var shiftRst = shiftReset;
    for (var i = 0; i < 3; i++) {
      shiftRst = flop(shiftClk, shiftRst).named('shift_reset_q$i');
    }

    // The pixel and shift edges line up, so a symbol sample on the edge where
    // the symbol changes is a race. A toggle from the pixel domain marks each
    // pixel edge, and one align pulse sets the load phase for all lanes.
    final toggle = Logic(name: 'pixel_toggle');
    Sequential(pixelClk, reset: pixelReset, [toggle < ~toggle]);
    // No reset on the synchronizer, so it holds real samples at reset release.
    final sync0 = harborMarkSync(
      flop(shiftClk, toggle).named('pixel_toggle_s0'),
    );
    final sync1 = harborMarkSync(
      flop(shiftClk, sync0).named('pixel_toggle_s1'),
    );
    final sync2 = harborMarkSync(
      flop(shiftClk, sync1).named('pixel_toggle_s2'),
    );
    final locked = Logic(name: 'phase_locked');
    // The first edge seen after reset aligns the gearboxes. The clocks come
    // from one PLL, so the phase stays correct after that.
    final align = (sync1 ^ sync2) & ~locked;
    Sequential(shiftClk, reset: shiftRst, [locked < locked | align]);

    TmdsSerializer serialize(Logic symbol) => TmdsSerializer(
      shiftClk: shiftClk,
      reset: shiftRst,
      symbol: symbol,
      align: align,
      target: target,
    );

    final ch0 = serialize(sym0);
    final ch1 = serialize(sym1);
    final ch2 = serialize(sym2);
    // TMDS clock channel: a fixed 0b1111100000 pattern is the pixel clock.
    final chClk = serialize(Const(0x3E0, width: 10));

    gpdi <= [chClk.q, ch2.q, ch1.q, ch0.q].concat();
    if (complement) {
      gpdiN <= [chClk.qn, ch2.qn, ch1.qn, ch0.qn].concat();
    }
  }
}
