/// Binds [Ddr3DeviceCore] to a [Ddr3Dfi] in simulation, and a script driver
/// that plays the controller side of a [Ddr3Dfi] from Dart.
library;

import 'dart:async';
import 'dart:collection';

import 'package:harbor/src/peripherals/ddr3/ddr3_dfi.dart';
import 'package:rohd/rohd.dart';

import 'ddr3_device_core.dart';

/// One DQ word as a Dart int. A 64-bit word with bit 63 set is negative,
/// as the device model keeps it.
int _word(BigInt v) => v.toSigned(64).toInt();

/// The DQ bits of word [v].
BigInt _bits64(int v, Ddr3DfiConfig c) =>
    BigInt.from(v).toUnsigned(c.dataWidth);

/// Pin levels of one command slot.
class Ddr3Pins {
  final bool rasN;
  final bool casN;
  final bool weN;
  final int bank;
  final int address;

  const Ddr3Pins(this.rasN, this.casN, this.weN, this.bank, this.address);

  /// Pins for [c]. Column bit 10 goes on A11, A10 is auto precharge and A12
  /// is high unless BC4.
  factory Ddr3Pins.of(Ddr3Cmd c) {
    int colAddr(int col) =>
        (col & 0x3FF) | ((col >> 10) & 1) << 11 | (c.bc4 ? 0 : 1 << 12);
    return switch (c.op) {
      Ddr3Op.act => Ddr3Pins(false, true, true, c.bank, c.row),
      Ddr3Op.rd => Ddr3Pins(true, false, true, c.bank, colAddr(c.col)),
      Ddr3Op.rda => Ddr3Pins(
        true,
        false,
        true,
        c.bank,
        colAddr(c.col) | 1 << 10,
      ),
      Ddr3Op.wr => Ddr3Pins(true, false, false, c.bank, colAddr(c.col)),
      Ddr3Op.wra => Ddr3Pins(
        true,
        false,
        false,
        c.bank,
        colAddr(c.col) | 1 << 10,
      ),
      Ddr3Op.pre => Ddr3Pins(false, true, false, c.bank, 0),
      Ddr3Op.prea => const Ddr3Pins(false, true, false, 0, 1 << 10),
      Ddr3Op.ref || Ddr3Op.sre => const Ddr3Pins(false, false, true, 0, 0),
      Ddr3Op.mrs => Ddr3Pins(false, false, false, c.bank, c.row),
      Ddr3Op.zqcl => const Ddr3Pins(true, true, false, 0, 1 << 10),
      Ddr3Op.zqcs => const Ddr3Pins(true, true, false, 0, 0),
      _ => const Ddr3Pins(true, true, true, 0, 0),
    };
  }

  /// The pins as a rank with mirrored address lines sees them: A3/A4,
  /// A5/A6, A7/A8 and BA0/BA1 swap.
  Ddr3Pins mirrored() {
    int swap(int v, int a, int b) {
      final x = ((v >> a) ^ (v >> b)) & 1;
      return v ^ (x << a | x << b);
    }

    return Ddr3Pins(
      rasN,
      casN,
      weN,
      swap(bank, 0, 1),
      swap(swap(swap(address, 3, 4), 5, 6), 7, 8),
    );
  }

  /// The command these pins carry to [rank] (JESD79-3F Table 82).
  Ddr3Cmd decode(int rank) {
    final a10 = (address >> 10) & 1 == 1;
    final col = (address & 0x3FF) | ((address >> 11) & 1) << 10;
    final bc4 = (address >> 12) & 1 == 0;
    return switch ((rasN, casN, weN)) {
      (false, true, true) => Ddr3Cmd.act(bank, address, rank: rank),
      (true, false, true) => Ddr3Cmd.rd(
        bank,
        col,
        rank: rank,
        bc4: bc4,
        ap: a10,
      ),
      (true, false, false) => Ddr3Cmd.wr(
        bank,
        col,
        rank: rank,
        bc4: bc4,
        ap: a10,
      ),
      (false, true, false) =>
        a10 ? Ddr3Cmd.prea(rank: rank) : Ddr3Cmd.pre(bank, rank: rank),
      (false, false, true) => Ddr3Cmd.ref(rank: rank),
      (false, false, false) => Ddr3Cmd.mrs(bank, address, rank: rank),
      (true, true, false) =>
        a10 ? Ddr3Cmd.zqcl(rank: rank) : Ddr3Cmd.zqcs(rank: rank),
      (true, true, true) => Ddr3Cmd.nop(rank: rank),
    };
  }
}

/// What the core bench and the pad model read from a bench.
abstract interface class Ddr3BenchView {
  /// Controller cycles sampled so far.
  int get cycle;

  /// First slot of the next cycle.
  int get slot;

  /// The first rule break, or null.
  Ddr3RuleViolation? get violation;

  /// Commands with their slot, in order. NOP and DES are left out.
  List<(int, Ddr3Cmd)> get commands;

  int? get resetReleaseSlot;
  int? get ckeSlot;

  /// Delay of [sel] for one bit of [lane].
  int delay(int rank, int lane, int bit, Ddr3DlySel sel);

  /// Ends the run: checks the model at the current slot.
  void finish();
}

/// Pad timing between the PHY and the device: it changes data that the
/// delays put outside its eye, and gives the gate response.
abstract class Ddr3PadHooks {
  /// Read [beats] of [rank] as the PHY captures them.
  List<int> read(int rank, List<int> beats);

  /// Write [beats] with DM [masks] to [rank] as the device captures them.
  (List<int>, List<int>) write(int rank, List<int> beats, List<int> masks);

  /// Lanes of [rank] whose read gate opens in the preamble.
  int gate(int rank);
}

class _Read {
  final int start;
  final int rank;
  final List<int> beats;

  const _Read(this.start, this.rank, this.beats);
}

/// Plays the PHY: samples the controller side of [dfi] on each falling edge
/// of the clock and plays it into [device].
///
/// Slot `n * ratio + p` of controller cycle `n` is tCK cycle `n * ratio + p`
/// of the device. Cycle 0 is the first cycle with a known `dfi_reset_n`.
/// Values the bench drives at the falling edge of cycle `n` are the cycle `n`
/// inputs, which the controller registers at the next rising edge.
///
/// The bench checks:
/// - every JESD79-3F rule of the device, with mirrored decode on odd ranks
///   when [Ddr3DeviceCore.mirrorOddRanks] is set,
/// - CKE of all ranks rising together at power up,
/// - `dfi_rddata_en` and `dfi_rddata_cs` against each read,
/// - write data runs of 2 or 4 slots,
/// - no ACT, RD, WR, PRE or MRS to both ranks when odd ranks are mirrored,
/// - an idle bus while `dfi_ctrlupd_req` or `dfi_phyupd_ack` is high, and the
///   `dfi_phyupd_ack` deadline,
/// - the delay port handshake.
///
/// Read data comes back [rdDelay] slots after the first read enable slot.
/// The first rule break stops the bench and is kept in [violation].
class Ddr3DfiDeviceBench implements Ddr3BenchView {
  final Ddr3Dfi dfi;
  final Ddr3DeviceCore device;

  /// Controller cycles from the first `dfi_init_start` to
  /// `dfi_init_complete`.
  final int phyInitCycles;

  /// Slots from the read enable to the read data, `ratio` to `tphyRdlat`.
  final int rdDelay;

  /// Cycles from a delay request to its ack.
  final int dlyAckCycles;

  /// Delay of one tap in ps, for write leveling.
  final int psPerTap;

  /// Cycles the PHY adds to tWLO before `dfi_wrlvl_resp_valid`.
  final int wrlvlPhyCycles;

  /// Cycles the PHY holds `dfi_ctrlupd_ack`.
  final int ctrlupdCycles;

  /// Cycles where the PHY raises `dfi_phyupd_req`.
  final Set<int> phyupdAt;

  /// Cycles the PHY holds `dfi_phyupd_req` after the ack.
  final int phyupdCycles;

  /// A broken PHY: `dfi_phyupd_req` stays high for ever once raised, and the
  /// bench does not fault the controller for dropping its ack.
  final bool phyupdStuck;

  /// A broken PHY: once raised, `dfi_phyupd_req` stays high for tUpdMax
  /// cycles, drops for one cycle and rises again, for ever. The bench does
  /// not check the ack timing in this mode.
  final bool phyupdToggle;
  bool _toggleOn = false;

  /// Sees the beats and DM of each write burst, as the device gets them.
  void Function(List<int> beats, List<int> masks)? writeTap;

  Ddr3RuleViolation? violation;

  /// Pad timing, or null for ideal pads.
  Ddr3PadHooks? pads;

  /// Most cycles in a row with `dfi_dly_req` high.
  int maxDlyHold = 0;
  int _dlyHeld = 0;

  /// Test knobs: delay requests of this lane, or of every lane while
  /// [dlyDead] is set, get no ack. [rdDrop] returns no read data,
  /// [wlNoResp] no leveling response, and [wlForce] forces the leveling
  /// sample of a lane.
  int? dlyDeadLane;
  bool dlyDead = false;
  bool rdDrop = false;
  bool wlNoResp = false;
  final Map<int, int> wlForce = {};
  bool _wlEn = false;

  /// Ranks of the WR commands that wait for their data.
  final Queue<int> _wrRanks = Queue();

  /// Commands with their slot, in order. NOP and DES are left out.
  final List<(int, Ddr3Cmd)> commands = [];

  int? resetReleaseSlot;
  int? ckeSlot;

  /// Cycles where `dfi_ctrlupd_ack` was high.
  final List<int> ctrlupdAcks = [];

  int _cycle = -1;
  bool _resetN = false;
  late final List<bool> _cke;
  late final List<bool> _selfRefresh;
  bool _ckeStarted = false;
  int? _initStartAt;

  final List<int> _wrBeats = [];
  final List<int> _wrMasks = [];
  int _wrStart = 0;

  /// Expected `dfi_rddata_en` slots with their rank.
  final Map<int, int> _rdEn = {};

  /// Read data to return, two beats per slot.
  final Map<int, (int, int)> _rdData = {};
  final Map<int, int> _rdGate = {};
  int _rdLast = -1;

  final Map<(int, int, int, int), int> _delays = {};
  int? _dlyAckAt;
  int? _dlyAckedAt;
  List<int>? _dlyReq;

  (int, int)? _wrlvlResp;

  bool _ctrlupdServed = false;
  int _ctrlupdFrom = -1;
  int _ctrlupdTo = -2;

  bool _phyupdReq = false;
  int _phyupdReqAt = 0;
  int? _phyupdAckAt;

  /// Cycles from the last `dfi_phyupd_req` to its `dfi_phyupd_ack`.
  int? phyupdAckDelay;

  Ddr3DfiDeviceBench(
    Logic clk,
    this.dfi,
    this.device, {
    this.phyInitCycles = 4,
    int? rdDelay,
    this.dlyAckCycles = 2,
    this.psPerTap = 78,
    this.wrlvlPhyCycles = 2,
    this.ctrlupdCycles = 4,
    this.phyupdAt = const {},
    this.phyupdCycles = 4,
    this.phyupdStuck = false,
    this.phyupdToggle = false,
  }) : rdDelay = rdDelay ?? dfi.config.tphyRdlat {
    final c = dfi.config;
    if (this.rdDelay < c.ratio || this.rdDelay > c.tphyRdlat) {
      throw ArgumentError.value(this.rdDelay, 'rdDelay');
    }
    if (ctrlupdCycles > c.tUpdMax || phyupdCycles > c.tUpdMax) {
      throw ArgumentError('update window above tUpdMax');
    }
    _cke = List.filled(c.ranks, false);
    _selfRefresh = List.filled(c.ranks, false);
    _drive();
    clk.glitch.listen((g) {
      if (g.previousValue == LogicValue.one && g.newValue == LogicValue.zero) {
        _onCycle();
      }
    });
  }

  Ddr3DfiConfig get _cfg => dfi.config;

  /// Controller cycles sampled so far.
  int get cycle => _cycle;

  /// First slot of the next cycle.
  int get slot => (_cycle + 1) * _cfg.ratio;

  /// Delay of [sel] for one bit of [lane]. Without per bit delays the lane
  /// delay is kept under bit 0.
  int delay(int rank, int lane, int bit, Ddr3DlySel sel) =>
      _delays[(rank, lane, _bitKey(bit, sel), sel.index)] ?? 0;

  int _bitKey(int bit, Ddr3DlySel sel) {
    final c = _cfg;
    final perBit = switch (sel) {
      Ddr3DlySel.writeDq => c.perBitWrite,
      Ddr3DlySel.readDq => c.perBitRead,
      _ => false,
    };
    return perBit || bit > ddr3DlyBitDm ? bit : 0;
  }

  bool _hasDelay(Ddr3DlySel sel) => switch (sel) {
    Ddr3DlySel.writeDqs ||
    Ddr3DlySel.writeDq ||
    Ddr3DlySel.writeLat => _cfg.hasOdelay,
    Ddr3DlySel.readGate => _cfg.gateTaps > 0,
    _ => true,
  };

  Never _err(int s, String what) => throw Ddr3RuleViolation('DFI', s, what);

  void _onCycle() {
    if (violation != null) return;
    if (_cycle < 0 && !dfi.resetN.value.isValid) return;
    _cycle++;
    try {
      _sample();
      _drive();
    } on Ddr3RuleViolation catch (v) {
      violation ??= v;
    }
  }

  int _bits(Logic l, int p, int w) {
    final v = l.value.getRange(p * w, (p + 1) * w);
    if (!v.isValid) _err(_cycle * _cfg.ratio + p, '${l.name} X');
    return v.toInt();
  }

  BigInt _wide(Logic l, int p, int w) {
    final v = l.value.getRange(p * w, (p + 1) * w);
    if (!v.isValid) _err(_cycle * _cfg.ratio + p, '${l.name} X');
    return v.toBigInt();
  }

  bool _bit(Logic l) => _bits(l, 0, 1) == 1;

  void _sample() {
    final c = _cfg;
    final base = _cycle * c.ratio;
    final rn = _bit(dfi.resetN);
    if (rn != _resetN) {
      if (rn) {
        device.resetRelease(base);
        resetReleaseSlot = base;
      } else {
        device.resetAssert(base);
        _ckeStarted = false;
        _cke.fillRange(0, _cke.length, false);
      }
      _resetN = rn;
    }
    if (_initStartAt == null && _bit(dfi.initStart)) _initStartAt = _cycle;
    final idle = _bit(dfi.ctrlupdReq) || _bit(dfi.phyupdAck);
    for (var p = 0; p < c.ratio; p++) {
      _slot(base + p, p, idle);
    }
    _updates(base);
    _dly(base);
    final wlEn = _bit(dfi.wrlvlEn);
    if (wlEn != _wlEn) {
      _wlEn = wlEn;
      final lv = [
        for (var r = 0; r < c.ranks; r++)
          if (device.modeRegister(1, rank: r) & 0x80 != 0) r,
      ];
      if (wlEn && lv.isEmpty) _err(base, 'dfi_wrlvl_en with no rank leveling');
      for (final r in wlEn ? lv : [for (var r = 0; r < c.ranks; r++) r]) {
        device.wlDqs(base, wlEn, rank: r);
      }
    }
    _wrlvl(base);
  }

  void _slot(int s, int p, bool idle) {
    final c = _cfg;
    final cs = _bits(dfi.csN, p, c.ranks);
    final cke = _bits(dfi.cke, p, c.ranks);
    final odt = _bits(dfi.odt, p, c.ranks);
    final pins = Ddr3Pins(
      _bits(dfi.rasN, p, 1) == 1,
      _bits(dfi.casN, p, 1) == 1,
      _bits(dfi.weN, p, 1) == 1,
      _bits(dfi.bank, p, c.bankWidth),
      _bits(dfi.address, p, c.addressWidth),
    );
    final all = (1 << c.ranks) - 1;
    if (idle && cs != all && _ckeStarted) _err(s, 'command in an update');
    // Mirrored ranks decode the address pins apart, so a broadcast works
    // only for commands that do not use them.
    if (cs == 0 && c.ranks > 1 && device.mirrorOddRanks) {
      final op = pins.decode(0).op;
      if (const [
        Ddr3Op.act,
        Ddr3Op.rd,
        Ddr3Op.rda,
        Ddr3Op.wr,
        Ddr3Op.wra,
        Ddr3Op.pre,
        Ddr3Op.mrs,
      ].contains(op)) {
        _err(s, '${op.name.toUpperCase()} to both mirrored ranks');
      }
    }
    // Data first: a burst that ends in this slot comes before a command.
    _writeSlot(s, p, idle);
    for (var r = 0; r < c.ranks; r++) {
      device.odt(s, (odt >> r) & 1 == 1, rank: r);
    }
    if (!_ckeStarted && cke != 0) {
      if (cke != all)
        _err(s, 'CKE ranks rise apart, 0b${cke.toRadixString(2)}');
      device.ckeHigh(s);
      ckeSlot = s;
      _cke.fillRange(0, _cke.length, true);
      _ckeStarted = true;
    }
    for (var r = 0; r < c.ranks; r++) {
      final high = (cke >> r) & 1 == 1;
      final selected = (cs >> r) & 1 == 0;
      final mine = r.isOdd && device.mirrorOddRanks ? pins.mirrored() : pins;
      final cmd = selected ? mine.decode(r) : Ddr3Cmd.nop(rank: r);
      if (!_ckeStarted) {
        if (selected && _resetN) _command(s, cmd);
        continue;
      }
      if (high == _cke[r]) {
        if (high) _command(s, cmd);
        continue;
      }
      _cke[r] = high;
      if (!high) {
        final sr = cmd.op == Ddr3Op.ref;
        _selfRefresh[r] = sr;
        _command(s, sr ? Ddr3Cmd.sre(rank: r) : Ddr3Cmd.pde(rank: r));
      } else {
        final sr = _selfRefresh[r];
        _selfRefresh[r] = false;
        _command(s, sr ? Ddr3Cmd.srx(rank: r) : Ddr3Cmd.pdx(rank: r));
      }
    }
    final en = _bits(dfi.rddataEn, p, 1) == 1;
    final want = _rdEn.remove(s);
    if (en != (want != null)) {
      _err(s, 'dfi_rddata_en ${en ? 'high' : 'low'} at $s');
    }
    if (en) {
      final rank = _bits(dfi.rddataCs, p, c.rankWidth);
      if (rank != want) _err(s, 'dfi_rddata_cs $rank, read from rank $want');
    }
    if (idle && (en || _rdData.isNotEmpty)) _err(s, 'read in an update');
  }

  void _command(int s, Ddr3Cmd cmd) {
    device.command(s, cmd);
    if (cmd.op != Ddr3Op.nop && cmd.op != Ddr3Op.des) commands.add((s, cmd));
    if (cmd.isWrite) _wrRanks.add(cmd.rank);
    while (device.readData.isNotEmpty) {
      final b = device.readData.removeFirst();
      final p = pads;
      final r = _Read(
        b.cycle,
        b.rank,
        p == null ? b.beats : p.read(b.rank, b.beats),
      );
      final gate = p == null ? 0 : p.gate(b.rank);
      final at = r.start + rdDelay;
      if (at <= _rdLast) _err(s, 'read data out of order');
      for (var k = 0; k < r.beats.length ~/ 2; k++) {
        _rdEn[r.start + k] = r.rank;
        if (rdDrop) continue;
        _rdData[at + k] = (r.beats[2 * k], r.beats[2 * k + 1]);
        _rdGate[at + k] = gate;
        _rdLast = at + k;
      }
    }
  }

  void _writeSlot(int s, int p, bool idle) {
    final c = _cfg;
    final en = _bits(dfi.wrdataEn, p, 1) == 1;
    if (en) {
      if (idle) _err(s, 'write data in an update');
      if (_wrBeats.isEmpty) _wrStart = s;
      final d = _wide(dfi.wrdata, p, 2 * c.dataWidth);
      final m = _bits(dfi.wrdataMask, p, 2 * c.lanes);
      final mask = (BigInt.one << c.dataWidth) - BigInt.one;
      _wrBeats
        ..add(_word(d & mask))
        ..add(_word(d >> c.dataWidth & mask));
      _wrMasks
        ..add(m & ((1 << c.lanes) - 1))
        ..add(m >> c.lanes);
      if (_wrBeats.length == 8) _flushWrite(s);
    } else if (_wrBeats.isNotEmpty) {
      _flushWrite(s);
    }
  }

  void _flushWrite(int s) {
    if (_wrBeats.length != 8 && _wrBeats.length != 4) {
      _err(s, 'dfi_wrdata_en run of ${_wrBeats.length ~/ 2} slots');
    }
    final rank = _wrRanks.isEmpty ? 0 : _wrRanks.removeFirst();
    final p = pads;
    final (beats, masks) = p == null
        ? (List.of(_wrBeats), List.of(_wrMasks))
        : p.write(rank, List.of(_wrBeats), List.of(_wrMasks));
    // The data came wrdataLead slots early, and the PHY delays it by the
    // lead. Per lane write latency is in the pad model.
    writeTap?.call(beats, masks);
    device.writeData(_wrStart - _cfg.tphyWrlat + _cfg.wrdataLead, beats, masks);
    _wrBeats.clear();
    _wrMasks.clear();
  }

  void _updates(int s) {
    final c = _cfg;
    final req = _bit(dfi.ctrlupdReq);
    if (!req) _ctrlupdServed = false;
    if (req && !_ctrlupdServed) {
      _ctrlupdServed = true;
      _ctrlupdFrom = _cycle + 1;
      _ctrlupdTo = _cycle + ctrlupdCycles;
    }

    final ack = _bit(dfi.phyupdAck);
    if (phyupdToggle) {
      if (phyupdAt.contains(_cycle)) _toggleOn = true;
      if (!_toggleOn) return;
      if (_phyupdReq && _cycle - _phyupdReqAt >= c.tUpdMax) {
        _phyupdReq = false;
      } else if (!_phyupdReq) {
        _phyupdReq = true;
        _phyupdReqAt = _cycle;
      }
      return;
    }
    if (phyupdAt.contains(_cycle) && !_phyupdReq) {
      _phyupdReq = true;
      _phyupdReqAt = _cycle;
      _phyupdAckAt = null;
    }
    if (_phyupdReq) {
      if (ack) {
        if (_phyupdAckAt == null) {
          _phyupdAckAt = _cycle;
          phyupdAckDelay = _cycle - _phyupdReqAt;
        }
        if (_cycle - _phyupdAckAt! >= phyupdCycles && !phyupdStuck) {
          _phyupdReq = false;
        }
      } else if (phyupdStuck) {
        // A stuck request is never answered on time, and that is fine.
      } else if (_phyupdAckAt != null) {
        _err(s, 'dfi_phyupd_ack low before dfi_phyupd_req');
      } else if (_cycle - _phyupdReqAt >= c.tPhyupdResp) {
        _err(s, 'no dfi_phyupd_ack in ${c.tPhyupdResp} cycles');
      }
    } else if (ack &&
        _phyupdAckAt != null &&
        _cycle - _phyupdAckAt! > phyupdCycles + 1) {
      _err(s, 'dfi_phyupd_ack high after dfi_phyupd_req dropped');
    }
  }

  void _dly(int s) {
    final c = _cfg;
    final req = _bit(dfi.dlyReq);
    _dlyHeld = req ? _dlyHeld + 1 : 0;
    if (_dlyHeld > maxDlyHold) maxDlyHold = _dlyHeld;
    if (_dlyAckedAt == _cycle - 1) {
      if (req) _err(s, 'dfi_dly_req held after dfi_dly_ack');
      return;
    }
    if (!req) {
      final dead = dlyDead || dlyDeadLane != null;
      if (_dlyAckAt != null && !dead) {
        _err(s, 'dfi_dly_req dropped before dfi_dly_ack');
      }
      _dlyAckAt = null;
      _dlyReq = null;
      return;
    }
    final fields = [
      _bits(dfi.dlyRank, 0, c.rankWidth),
      _bits(dfi.dlyLane, 0, c.laneWidth),
      _bits(dfi.dlyBit, 0, 4),
      _bits(dfi.dlySel, 0, 3),
      _bits(dfi.dlyOp, 0, 2),
      _bits(dfi.dlyValue, 0, c.delayWidth),
    ];
    final held = _dlyReq;
    if (held == null) {
      if (fields[0] >= c.ranks || fields[1] >= c.lanes) {
        _err(s, 'dfi_dly rank or lane out of range');
      }
      if (fields[2] > ddr3DlyBitDqs || fields[3] > 5 || fields[4] > 2) {
        _err(s, 'dfi_dly bit, sel or op out of range');
      }
      _dlyReq = fields;
      final dead = dlyDead || dlyDeadLane == fields[1];
      _dlyAckAt = dead ? -10 : _cycle + dlyAckCycles;
    } else {
      for (var i = 0; i < fields.length; i++) {
        if (fields[i] != held[i])
          _err(s, 'dfi_dly fields changed in a request');
      }
    }
  }

  void _wrlvl(int s) {
    if (!_bit(dfi.wrlvlStrobe)) return;
    final c = _cfg;
    if (!_bit(dfi.wrlvlEn)) _err(s, 'dfi_wrlvl_strobe without dfi_wrlvl_en');
    final ranks = [
      for (var r = 0; r < c.ranks; r++)
        if (device.modeRegister(1, rank: r) & 0x80 != 0) r,
    ];
    if (ranks.length != 1) {
      throw Ddr3RuleViolation('write leveling', s, 'ranks in leveling $ranks');
    }
    final rank = ranks.single;
    var bits = 0;
    var at = s;
    for (var l = 0; l < c.lanes; l++) {
      final d = delay(rank, l, ddr3DlyBitDqs, Ddr3DlySel.writeDqs) * psPerTap;
      final w = device.writeLevelSample(s, l, d, rank: rank);
      bits |= (wlForce[l] ?? w.bit) << l;
      if (w.cycle > at) at = w.cycle;
    }
    final cyc = (at + c.ratio - 1) ~/ c.ratio + wrlvlPhyCycles;
    if (!wlNoResp) _wrlvlResp = (cyc, bits);
  }

  void _drive() {
    final c = _cfg;
    final n = _cycle;
    final ready = _initStartAt != null && n - _initStartAt! >= phyInitCycles;
    dfi.initComplete.put(ready ? 1 : 0);

    final ack = n >= _ctrlupdFrom && n <= _ctrlupdTo;
    if (ack) ctrlupdAcks.add(n);
    dfi.ctrlupdAck.put(ack ? 1 : 0);
    dfi.phyupdReq.put(_phyupdReq ? 1 : 0);

    final dly = _dlyAckAt == n;
    if (dly) {
      final f = _dlyReq!;
      final sel = Ddr3DlySel.values[f[3]];
      if (_hasDelay(sel)) {
        final key = (f[0], f[1], _bitKey(f[2], sel), sel.index);
        final max = (1 << c.delayWidth) - 1;
        final old = _delays[key] ?? 0;
        final v = switch (Ddr3DlyOp.values[f[4]]) {
          Ddr3DlyOp.load => f[5],
          Ddr3DlyOp.stepUp => old < max ? old + 1 : max,
          Ddr3DlyOp.stepDown => old > 0 ? old - 1 : 0,
        };
        _delays[key] = v;
      }
      _dlyAckedAt = n;
      _dlyAckAt = null;
      _dlyReq = null;
    }
    dfi.dlyAck.put(dly ? 1 : 0);

    final wl = _wrlvlResp;
    final wlNow = wl != null && wl.$1 == n;
    dfi.wrlvlResp.put(wlNow ? wl.$2 : 0);
    dfi.wrlvlRespValid.put(wlNow ? 1 : 0);
    if (wlNow) _wrlvlResp = null;
    var data = BigInt.zero;
    var valid = 0;
    var gate = 0;
    for (var p = 0; p < c.ratio; p++) {
      final beat = _rdData.remove(n * c.ratio + p);
      final g = _rdGate.remove(n * c.ratio + p);
      if (beat == null) continue;
      gate = g ?? 0;
      valid |= 1 << p;
      final pair = _bits64(beat.$1, c) | _bits64(beat.$2, c) << c.dataWidth;
      data |= pair << (2 * c.dataWidth * p);
    }
    dfi.rdlvlResp.put(gate);
    dfi.rddata.put(LogicValue.ofBigInt(data, dfi.rddata.width));
    dfi.rddataValid.put(valid);
  }

  /// Ends the run: checks the model at the current slot and that no read
  /// enable or read data is still owed.
  void finish() {
    if (violation != null) return;
    try {
      device.finish(slot);
      if (_wrBeats.isNotEmpty) _err(slot, 'write data run open');
      if (_rdEn.isNotEmpty || _rdData.isNotEmpty) {
        _err(slot, 'read data owed at finish');
      }
    } on Ddr3RuleViolation catch (v) {
      violation ??= v;
    }
  }
}

/// Plays the controller side of a [Ddr3Dfi] from a script of slots. Values
/// for cycle `n` go on the DFI right after its rising edge. Inputs are read
/// at the rising edge that ends their cycle.
class Ddr3DfiScript {
  final Ddr3Dfi dfi;

  /// Slot where RESET# goes high.
  int resetHighAt = 1 << 40;

  /// Slot where CKE goes high on all ranks.
  int ckeHighAt = 1 << 40;

  final Map<int, (Ddr3Cmd, int)> _cmds = {};
  final Map<int, (int, int, int, int)> _wr = {};
  final Map<int, int> _rdEn = {};
  final List<(int, bool, int)> _odt = [];

  /// Cycles with `dfi_ctrlupd_req` high.
  final Set<int> ctrlupdReq = {};

  /// Cycles with `dfi_phyupd_ack` high.
  final Set<int> phyupdAck = {};

  /// Cycles with `dfi_wrlvl_en` high.
  final Set<int> wrlvlEn = {};

  /// Cycles with a `dfi_wrlvl_strobe` pulse.
  final Set<int> wrlvlStrobe = {};

  final List<(int, List<int>)> _dlyQueue = [];
  List<int>? _dlyNow;
  int _dlyFrom = 0;

  /// Drops a delay request after this many cycles even with no ack, as a
  /// broken controller would. Null holds it until the ack.
  int? dlyHoldCycles;

  /// Read data the PHY returned, in arrival order.
  final List<int> readBeats = [];

  /// `dfi_ctrlupd_ack` and `dfi_dly_ack` cycles seen.
  final List<int> ctrlupdAcks = [];
  final List<int> dlyAcks = [];

  /// Write leveling responses with their cycle.
  final List<(int, int)> wrlvlResps = [];

  int _cycle = -1;

  Ddr3DfiScript(Logic clk, this.dfi) {
    _apply();
    clk.posedge.listen((_) {
      _collect();
      _cycle++;
      _apply();
    });
  }

  Ddr3DfiConfig get _cfg => dfi.config;

  /// Sends [cmd] at slot [s] to the ranks in [rankMask].
  void command(int s, Ddr3Cmd cmd, {int rankMask = 1}) =>
      _cmds[s] = (cmd, rankMask);

  /// ODT of [rank] is [high] from slot [s].
  void odt(int s, bool high, {int rank = 0}) => _odt.add((s, high, rank));

  /// WR at slot [s] with [beats] and DM [masks], at write latency [wl].
  void write(int s, Ddr3Cmd cmd, int wl, List<int> beats, List<int> masks) {
    command(s, cmd, rankMask: 1 << cmd.rank);
    final first = s + wl + _cfg.tphyWrlat - _cfg.wrdataLead;
    for (var k = 0; k < beats.length ~/ 2; k++) {
      _wr[first + k] = (
        beats[2 * k],
        beats[2 * k + 1],
        masks[2 * k],
        masks[2 * k + 1],
      );
    }
  }

  /// RD at slot [s], read latency [rl].
  void read(int s, Ddr3Cmd cmd, int rl) {
    command(s, cmd, rankMask: 1 << cmd.rank);
    final n = cmd.bc4 ? 2 : 4;
    for (var k = 0; k < n; k++) {
      _rdEn[s + rl + k] = cmd.rank;
    }
  }

  /// A delay request from cycle [cycle], held until the ack.
  void delay(
    int cycle, {
    int rank = 0,
    required int lane,
    required int bit,
    required Ddr3DlySel sel,
    Ddr3DlyOp op = Ddr3DlyOp.load,
    int value = 0,
  }) => _dlyQueue.add((cycle, [rank, lane, bit, sel.index, op.index, value]));

  bool _odtAt(int s, int rank) {
    var v = false;
    var at = -1;
    for (final (t, h, r) in _odt) {
      if (r == rank && t <= s && t >= at) {
        v = h;
        at = t;
      }
    }
    return v;
  }

  bool _one(Logic l) => l.value == LogicValue.one;

  void _collect() {
    if (_cycle < 0) return;
    final c = _cfg;
    if (_one(dfi.ctrlupdAck)) ctrlupdAcks.add(_cycle);
    if (_one(dfi.dlyAck)) {
      dlyAcks.add(_cycle);
      _dlyNow = null;
    }
    if (_one(dfi.wrlvlRespValid)) {
      wrlvlResps.add((_cycle, dfi.wrlvlResp.value.toInt()));
    }
    final valid = dfi.rddataValid.value;
    if (!valid.isValid) return;
    for (var p = 0; p < c.ratio; p++) {
      if (valid[p] != LogicValue.one) continue;
      final w = 2 * c.dataWidth;
      final d = dfi.rddata.value.getRange(p * w, (p + 1) * w).toBigInt();
      final mask = (BigInt.one << c.dataWidth) - BigInt.one;
      readBeats
        ..add(_word(d & mask))
        ..add(_word(d >> c.dataWidth & mask));
    }
  }

  void _apply() {
    final c = _cfg;
    final n = _cycle < 0 ? 0 : _cycle;
    final base = n * c.ratio;
    var csN = 0, cke = 0, odt = 0, ras = 0, cas = 0, we = 0, ren = 0, rcs = 0;
    var bank = BigInt.zero, addr = BigInt.zero, wd = BigInt.zero;
    var wm = BigInt.zero;
    var wen = 0;
    final allRanks = (1 << c.ranks) - 1;
    for (var p = 0; p < c.ratio; p++) {
      final s = base + p;
      final entry = _cmds[s];
      final pins = Ddr3Pins.of(entry?.$1 ?? const Ddr3Cmd.nop());
      final sel = entry == null ? 0 : entry.$2;
      csN |= (allRanks & ~sel) << (p * c.ranks);
      if (s >= ckeHighAt) cke |= allRanks << (p * c.ranks);
      for (var r = 0; r < c.ranks; r++) {
        if (_odtAt(s, r)) odt |= 1 << (p * c.ranks + r);
      }
      if (pins.rasN) ras |= 1 << p;
      if (pins.casN) cas |= 1 << p;
      if (pins.weN) we |= 1 << p;
      bank |= BigInt.from(pins.bank) << (p * c.bankWidth);
      addr |= BigInt.from(pins.address) << (p * c.addressWidth);
      final w = _wr[s];
      if (w != null) {
        wen |= 1 << p;
        final pair = _bits64(w.$1, c) | _bits64(w.$2, c) << c.dataWidth;
        wd |= pair << (2 * c.dataWidth * p);
        wm |= BigInt.from(w.$3 | w.$4 << c.lanes) << (2 * c.lanes * p);
      }
      final rr = _rdEn[s];
      if (rr != null) {
        ren |= 1 << p;
        rcs |= rr << (p * c.rankWidth);
      }
    }
    if (_dlyNow == null &&
        _dlyQueue.isNotEmpty &&
        _dlyQueue.first.$1 <= n &&
        !dlyAcks.contains(n - 1)) {
      _dlyNow = _dlyQueue.removeAt(0).$2;
      _dlyFrom = n;
    }
    final hold = dlyHoldCycles;
    if (hold != null && _dlyNow != null && n - _dlyFrom >= hold) {
      _dlyNow = null;
    }
    final d = _dlyNow ?? const [0, 0, 0, 0, 0, 0];
    dfi.resetN.inject(base >= resetHighAt ? 1 : 0);
    dfi.csN.inject(csN);
    dfi.cke.inject(cke);
    dfi.odt.inject(odt);
    dfi.rasN.inject(ras);
    dfi.casN.inject(cas);
    dfi.weN.inject(we);
    dfi.bank.inject(LogicValue.ofBigInt(bank, dfi.bank.width));
    dfi.address.inject(LogicValue.ofBigInt(addr, dfi.address.width));
    dfi.wrdataEn.inject(wen);
    dfi.wrdata.inject(LogicValue.ofBigInt(wd, dfi.wrdata.width));
    dfi.wrdataMask.inject(LogicValue.ofBigInt(wm, dfi.wrdataMask.width));
    dfi.rddataEn.inject(ren);
    dfi.rddataCs.inject(rcs);
    dfi.initStart.inject(1);
    dfi.ctrlupdReq.inject(ctrlupdReq.contains(n) ? 1 : 0);
    dfi.phyupdAck.inject(phyupdAck.contains(n) ? 1 : 0);
    dfi.wrlvlEn.inject(wrlvlEn.contains(n) ? 1 : 0);
    dfi.wrlvlStrobe.inject(wrlvlStrobe.contains(n) ? 1 : 0);
    dfi.rdlvlGateEn.inject(0);
    dfi.dlyReq.inject(_dlyNow == null ? 0 : 1);
    dfi.dlyRank.inject(d[0]);
    dfi.dlyLane.inject(d[1]);
    dfi.dlyBit.inject(d[2]);
    dfi.dlySel.inject(d[3]);
    dfi.dlyOp.inject(d[4]);
    dfi.dlyValue.inject(d[5]);
  }
}

/// Runs the simulation until [done] or [maxCycles] rising edges of [clk].
/// The clock period must be 10.
Future<void> runUntil(
  Logic clk,
  bool Function() done, {
  required int maxCycles,
}) async {
  Simulator.setMaxSimTime(10 * maxCycles + 20);
  final run = Simulator.run();
  try {
    for (var i = 0; i < maxCycles && !done(); i++) {
      await clk.nextPosedge;
    }
  } finally {
    Simulator.endSimulation();
    await run;
  }
}
