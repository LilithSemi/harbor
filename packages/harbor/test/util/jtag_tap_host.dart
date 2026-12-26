import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';

/// Next state of the outer TAP for [tms].
int jtagTapNextState(int state, int tms) {
  final table = <int, List<int>>{
    jtagTapTlr: [jtagTapIdle, jtagTapTlr],
    jtagTapIdle: [jtagTapIdle, jtagTapSelDr],
    jtagTapSelDr: [jtagTapCapDr, jtagTapSelIr],
    jtagTapCapDr: [jtagTapShDr, jtagTapEx1Dr],
    jtagTapShDr: [jtagTapShDr, jtagTapEx1Dr],
    jtagTapEx1Dr: [jtagTapPauseDr, jtagTapUpdDr],
    jtagTapPauseDr: [jtagTapPauseDr, jtagTapEx2Dr],
    jtagTapUpdDr: [jtagTapIdle, jtagTapSelDr],
    jtagTapEx2Dr: [jtagTapShDr, jtagTapUpdDr],
    jtagTapSelIr: [jtagTapCapIr, jtagTapTlr],
  };
  return table[state]![tms];
}

/// Bit-bang model of the Cyclone IV config JTAG user register. TCK is slower
/// than the system clock by [half] system clock cycles per level.
///
/// The hard TAP has no TDO stage on the user path, so the host sees `tdouser`
/// as it is after the rising TCK edge of the shift. The model changes
/// `shiftuser` and `updateuser` at the rising TCK edge when [shiftAtRise] is
/// set, and while TCK is low otherwise.
class JtagTapHost {
  final Logic clk, jtck, jtms, jtdi, jshift, jupdate, usr1, jtdo1;
  final int half;
  final bool shiftAtRise;
  int unstable = 0;
  int tap = jtagTapTlr;

  JtagTapHost(
    this.clk,
    this.jtck,
    this.jtms,
    this.jtdi,
    this.jshift,
    this.jupdate,
    this.usr1,
    this.jtdo1,
    this.half,
    this.shiftAtRise,
  );

  Future<void> wait(int n) async {
    for (var i = 0; i < n; i++) {
      await clk.nextPosedge;
    }
  }

  int get _tdo => jtdo1.value.isValid ? jtdo1.value.toInt() : 0;

  void _decode() {
    jshift.inject(tap == jtagTapShDr ? 1 : 0);
    jupdate.inject(tap == jtagTapUpdDr ? 1 : 0);
  }

  Future<int> pulse({required int tms, required int tdi, int user1 = 1}) async {
    usr1.inject(user1);
    jtms.inject(tms);
    jtdi.inject(tdi);
    await wait(half);
    tap = jtagTapNextState(tap, tms);
    jtck.inject(1);
    if (shiftAtRise) _decode();
    await wait(half - 1);
    final before = _tdo;
    await clk.nextPosedge;
    final seen = _tdo;
    if (before != seen) unstable++;
    jtck.inject(0);
    if (!shiftAtRise) _decode();
    return seen;
  }

  /// Walks a scan from Run-Test/Idle and returns the TDO of each shifted bit.
  Future<List<int>> scan(List<int> bits, {int user1 = 1}) async {
    await pulse(tms: 1, tdi: 0, user1: user1);
    await pulse(tms: 0, tdi: 0, user1: user1);
    await pulse(tms: 0, tdi: 0, user1: user1);
    final tdo = <int>[];
    for (var i = 0; i < bits.length; i++) {
      tdo.add(
        await pulse(
          tms: i == bits.length - 1 ? 1 : 0,
          tdi: bits[i],
          user1: user1,
        ),
      );
    }
    await pulse(tms: 1, tdi: 0, user1: user1);
    await pulse(tms: 0, tdi: 0, user1: user1);
    return tdo;
  }

  /// One tunnel frame like the nested-tap framing of OpenOCD. Returns the
  /// frame and the TDO bits of the whole scan.
  Future<(List<int>, List<int>)> tunnelFrame(
    int sel,
    int n,
    int payload,
  ) async {
    final frame = [
      sel & 1,
      for (var i = 0; i < 7; i++) (n >> i) & 1,
      for (var i = 0; i < (sel == 1 ? n + 1 : n); i++) (payload >> i) & 1,
      0,
      0,
      0,
    ];
    return (frame, await scan(frame));
  }

  Future<int> tunnelScan(int sel, int n, int payload) async {
    final (_, tdo) = await tunnelFrame(sel, n, payload);
    var captured = 0;
    for (var i = 8; i <= 8 + n && i < tdo.length; i++) {
      if (tdo[i] == 1) captured |= 1 << (i - 8);
    }
    return captured;
  }

  Future<void> innerIr(int ir) => tunnelScan(0, 5, ir);

  Future<int> innerDr(int n, int value) async =>
      (await tunnelScan(1, n, value) >> 1) & ((1 << n) - 1);

  Future<void> user0Scan(int bits) async {
    await scan([for (var i = 0; i < bits; i++) i.isEven ? 1 : 0], user1: 0);
  }

  /// Capture-DR, Exit1, Update-DR with no shift.
  Future<void> emptyScan() async {
    for (final t in [1, 0, 1, 1, 0]) {
      await pulse(tms: t, tdi: 0, user1: 0);
    }
  }

  /// Shifts [bits] and then leaves through Test-Logic-Reset.
  Future<void> abortScan(int bits) async {
    for (final t in [1, 0, 0]) {
      await pulse(tms: t, tdi: 0, user1: 0);
    }
    for (var i = 0; i < bits; i++) {
      await pulse(tms: 0, tdi: i.isEven ? 1 : 0, user1: 0);
    }
    for (var i = 0; i < 5; i++) {
      await pulse(tms: 1, tdi: 0, user1: 0);
    }
    await pulse(tms: 0, tdi: 0, user1: 0);
  }

  Future<void> idle(int n) async {
    for (var i = 0; i < n; i++) {
      await pulse(tms: 0, tdi: 0, user1: 0);
    }
  }

  /// One 10-bit USER0 scan that offers [byte] (or none) and returns the
  /// captured word.
  Future<int> uartScan(int? byte) async {
    final word = byte == null ? 0 : 1 | (byte << 1);
    final tdo = await scan([
      for (var i = 0; i < 10; i++) (word >> i) & 1,
    ], user1: 0);
    var captured = 0;
    for (var i = 0; i < 10; i++) {
      if (tdo[i] == 1) captured |= 1 << i;
    }
    return captured;
  }

  Future<void> dmiWrite(int addr, int data) =>
      innerDr(41, (addr << 34) | ((data & 0xFFFFFFFF) << 2) | 2);

  Future<int> dmiRead(int addr) async {
    await innerDr(41, (addr << 34) | 1);
    return ((await innerDr(41, 0)) >> 2) & 0xFFFFFFFF;
  }
}

/// The user register of the board: 8 bits that shift on
/// the rising TCK edge when `shiftuser` and `usr1user` are high, with
/// `tdouser` as bit 0, power-up value 0 and no load at Capture-DR.
class JtagBoardRegister extends Module {
  JtagBoardRegister(Logic clk, Logic jtck, Logic jshift, Logic jtdi) {
    clk = addInput('clk', clk);
    jtck = addInput('jtck', jtck);
    jshift = addInput('jshift', jshift);
    jtdi = addInput('jtdi', jtdi);
    final tdo = addOutput('tdo');
    final ck = Logic(name: 'ck', width: 3);
    final sh = Logic(name: 'sh', width: 3);
    final di = Logic(name: 'di', width: 2);
    final sr = Logic(name: 'sr', width: 8);
    Sequential(
      clk,
      [
        ck < [ck.getRange(0, 2), jtck].concat(),
        sh < [sh.getRange(0, 2), jshift].concat(),
        di < [di[0], jtdi].concat(),
        If(
          ck[1] & ~ck[2] & sh[2],
          then: [
            sr < [di[1], sr.getRange(1, 8)].concat(),
          ],
        ),
      ],
      reset: Const(0),
      resetValues: {sr: Const(0, width: 8)},
    );
    tdo <= sr[0];
  }
}
