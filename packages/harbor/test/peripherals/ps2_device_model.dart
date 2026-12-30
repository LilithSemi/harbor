import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';

/// A PS/2 device on the split lines of a [HarborPs2]. Each line is a wired
/// AND of the host and the device with a pull-up. The device makes the clock
/// with [half] host clocks for each half period.
class Ps2DeviceModel {
  final Logic clk;
  final int half;
  final Logic clkLow = Logic(name: 'dev_clk_low');
  final Logic dataLow = Logic(name: 'dev_data_low');
  late final Logic clkLine;
  late final Logic dataLine;

  /// Host clocks that CLK stayed low before the host released it, for the
  /// last request to send.
  int lastHold = 0;

  /// Host clocks from DATA low to the release of CLK, for the last request.
  int lastDataLead = 0;

  /// The parity and stop bits of the last byte that the host sent.
  int lastParity = 0;
  int lastStop = 0;

  Ps2DeviceModel.attach(HarborPs2 ps2, this.clk, {this.half = 40}) {
    clkLine = ~(ps2.output('ps2_clk_oe') | clkLow);
    dataLine = ~(ps2.output('ps2_data_oe') | dataLow);
    ps2.input('ps2_clk_in').srcConnection! <= clkLine;
    ps2.input('ps2_data_in').srcConnection! <= dataLine;
  }

  void idle() {
    clkLow.inject(0);
    dataLow.inject(0);
  }

  Future<void> wait(int n) async {
    for (var i = 0; i < n; i++) {
      await clk.nextPosedge;
    }
  }

  bool get _clk => clkLine.value.toBool();
  bool get _data => dataLine.value.toBool();

  static int oddParity(int byte) {
    var ones = 0;
    for (var i = 0; i < 8; i++) {
      ones += (byte >> i) & 1;
    }
    return ones.isEven ? 1 : 0;
  }

  /// Sends one frame to the host after [gap] host clocks with CLK high.
  /// [pulses] cuts the frame after that many clock pulses. When the host
  /// holds CLK low, the device stops the frame and gives false.
  Future<bool> send(
    int byte, {
    bool badParity = false,
    bool badStart = false,
    bool badStop = false,
    int pulses = 11,
    int gap = 150,
  }) async {
    final parity = oddParity(byte) ^ (badParity ? 1 : 0);
    final bits = [
      if (badStart) 1 else 0,
      for (var i = 0; i < 8; i++) (byte >> i) & 1,
      parity,
      if (badStop) 0 else 1,
    ];
    await wait(gap);
    for (final b in bits.take(pulses)) {
      if (!_clk) return _abort();
      dataLow.inject(b == 0 ? 1 : 0);
      await wait(half ~/ 2);
      if (!_clk) return _abort();
      clkLow.inject(1);
      await wait(half);
      clkLow.inject(0);
      await wait(half ~/ 2);
    }
    dataLow.inject(0);
    await wait(half);
    return true;
  }

  bool _abort() {
    clkLow.inject(0);
    dataLow.inject(0);
    return false;
  }

  /// Pulls CLK low for [cycles] host clocks.
  Future<void> pulseClock(int cycles) async {
    clkLow.inject(1);
    await wait(cycles);
    clkLow.inject(0);
  }

  /// Waits for a request to send and clocks in one byte. The device starts
  /// the clock [startDelay] host clocks after the host releases CLK. With
  /// [stopAfter], the device stops after that many clock pulses and gives
  /// null. With [nak], DATA stays high at the ACK bit. With [holdAck], DATA
  /// stays low after the ACK.
  Future<int?> receive({
    bool nak = false,
    bool holdAck = false,
    int startDelay = 50,
    int? stopAfter,
  }) async {
    while (_clk) {
      await clk.nextPosedge;
    }
    var low = 0;
    var dataLead = 0;
    while (!_clk) {
      await clk.nextPosedge;
      low++;
      if (!_data) dataLead++;
    }
    lastHold = low;
    lastDataLead = dataLead;
    if (_data) throw StateError('the host released CLK with DATA high');
    await wait(startDelay);
    final bits = <int>[];
    for (var i = 1; i <= 10; i++) {
      clkLow.inject(1);
      await wait(half);
      clkLow.inject(0);
      await clk.nextPosedge;
      bits.add(_data ? 1 : 0);
      if (stopAfter == i) return null;
      await wait(half - 1);
    }
    var byte = 0;
    for (var i = 0; i < 8; i++) {
      byte |= bits[i] << i;
    }
    lastParity = bits[8];
    lastStop = bits[9];
    if (!nak) dataLow.inject(1);
    await wait(half ~/ 2);
    clkLow.inject(1);
    await wait(half);
    clkLow.inject(0);
    await wait(half ~/ 2);
    if (!holdAck) dataLow.inject(0);
    await wait(half);
    return byte;
  }
}
