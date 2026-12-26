/// I2C bus model for tests: a PCA9548A style 8-channel mux and a DDR3 SPD
/// EEPROM on one of its channels. It listens to the bus lines in simulation,
/// pulls SDA low through [I2cSpdModel.sdaLow] and checks the master timing.
library;

import 'package:rohd/rohd.dart';

enum I2cSpdMode {
  /// The EEPROM answers with the image.
  good,

  /// No module: the EEPROM address gets no ACK.
  absent,

  /// The EEPROM answers with the stored CRC damaged.
  badCrc,
}

/// Minimum bus times in ns (UM10204 Table 10, PCA9548A data sheet). tHD;DAT
/// is the 300 ns a slave needs internally (UM10204 note on Table 10), not the
/// 0 ns of the table.
enum I2cSpeed {
  /// 100 kHz.
  standard(4700, 4000, 4700, 4000, 4000, 4700, 250, 300),

  /// 400 kHz.
  fast(1300, 600, 600, 600, 600, 1300, 100, 300);

  const I2cSpeed(
    this.tLow,
    this.tHigh,
    this.tSuSta,
    this.tHdSta,
    this.tSuSto,
    this.tBuf,
    this.tSuDat,
    this.tHdDat,
  );

  final int tLow;
  final int tHigh;
  final int tSuSta;
  final int tHdSta;
  final int tSuSto;
  final int tBuf;
  final int tSuDat;
  final int tHdDat;
}

/// The master broke a bus timing rule or drove X or Z.
class I2cTimingViolation implements Exception {
  final String rule;

  /// Simulation time in ns.
  final int timeNs;
  final String detail;

  const I2cTimingViolation(this.rule, this.timeNs, this.detail);

  @override
  String toString() => 'I2cTimingViolation($rule at $timeNs ns: $detail)';
}

enum _State { idle, addr, addrAck, rx, rxAck, tx, txAck }

enum _Target { none, mux, spd }

/// Open drain: the bench resolves `sda` as the wired-AND of the master and
/// [sdaLow], for example `sda <= ~(masterSdaLow | model.sdaLow)`, and `scl`
/// the same way with [sclLow]. With [stretchNs] above 0 the model holds SCL
/// low for that long after each falling edge inside a transfer. With
/// [stuckPulses] above 0 it holds SDA low from the start until that many SCL
/// pulses have gone by. A violation goes to [Simulator.throwException], so
/// [Simulator.run] throws it when the tick ends.
class I2cSpdModel {
  final Logic scl;
  final Logic sda;

  /// Active-low mux reset. Null means never in reset.
  final Logic? muxResetN;

  /// 7-bit addresses.
  final int muxAddr;
  final int spdAddr;

  /// Mux channel that carries the EEPROM.
  final int muxChannel;
  final I2cSpdMode mode;
  final I2cSpeed speed;

  /// Length of one simulation time unit in ns.
  final int nsPerUnit;

  /// Time the model holds SCL low after a falling edge in a transfer, in ns.
  final int stretchNs;

  /// SCL pulses a stuck SDA needs before it lets go.
  final int stuckPulses;

  /// Tells that the master has aborted on a bus fault. A violation at or
  /// after that time is dropped, for example the SDA release of an aborted
  /// transfer. Null checks every time.
  final bool Function()? aborted;

  /// The stuck SDA shows on the main bus from the start. Otherwise it shows
  /// only while the mux channel of the EEPROM is selected.
  final bool stuckMain;

  /// Every violation seen.
  final List<I2cTimingViolation> violations = [];

  /// High pulls SDA low.
  final Logic sdaLow = Logic(name: 'spd_model_sda_low');

  /// High pulls SCL low.
  final Logic sclLow = Logic(name: 'spd_model_scl_low');

  final List<int> _image;
  int _stuckLeft;
  int _control = 0;
  int? _pendingControl;
  int _ptr = 0;

  _State _state = _State.idle;
  _Target _target = _Target.none;
  bool _read = false;
  bool _firstData = false;
  bool _masterAck = false;
  int _bits = 0;
  int _shift = 0;
  int _tx = 0;

  bool _sclSeen = false;
  bool _sdaSeen = false;
  bool _selfDrive = false;
  bool _startInHigh = false;
  int? _sclRise;
  int? _sclFall;
  int? _sdaChange;
  int? _start;
  int? _stop;

  I2cSpdModel({
    required this.scl,
    required this.sda,
    this.muxResetN,
    required List<int> image,
    this.muxAddr = 0x74,
    this.spdAddr = 0x50,
    required this.muxChannel,
    this.mode = I2cSpdMode.good,
    this.speed = I2cSpeed.standard,
    this.nsPerUnit = 1,
    this.stretchNs = 0,
    this.stuckPulses = 0,
    this.stuckMain = false,
    this.aborted,
  }) : _stuckLeft = stuckPulses,
       _image = List<int>.generate(
         256,
         (i) => i < image.length ? image[i] & 0xFF : 0xFF,
       ) {
    if (mode == I2cSpdMode.badCrc) _image[126] ^= 0xFF;
    sdaLow.put(stuckPulses > 0 && stuckMain ? 1 : 0);
    sclLow.put(0);
    scl.glitch.listen(_onScl);
    sda.glitch.listen(_onSda);
    muxResetN?.glitch.listen((_) {
      if (!_inReset) return;
      _control = 0;
      _pendingControl = null;
      if (_target != _Target.none) _idle();
    });
  }

  /// Mux control register: bit n enables channel n.
  int get muxControl => _control;

  bool get _inReset {
    final r = muxResetN;
    return r != null && r.value != LogicValue.one;
  }

  static int? _bit(LogicValue v) => v.isValid ? v.toInt() : null;

  int get _now => Simulator.time * nsPerUnit;

  void _violate(String rule, String detail) {
    final v = I2cTimingViolation(rule, _now, detail);
    void report() {
      violations.add(v);
      Simulator.throwException(v, StackTrace.current);
    }

    final gone = aborted;
    if (gone == null) {
      report();
      return;
    }
    // The abort signal settles in the same timestamp, so ask after it.
    Simulator.injectAction(() {
      if (!gone()) report();
    });
  }

  void _min(String rule, int? since, int need) {
    if (since == null) return;
    final got = _now - since;
    if (got < need) _violate(rule, '$got ns, need $need ns');
  }

  void _drive(bool low) {
    _selfDrive = true;
    sdaLow.put(low ? 1 : 0);
    _selfDrive = false;
  }

  bool get _stuckShows => stuckMain || (_control >> muxChannel) & 1 == 1;

  void _stretch() {
    Simulator.injectAction(() => sclLow.put(1));
    // One unit past a clock edge, so the release never lands on an edge.
    final end = Simulator.time + (stretchNs + nsPerUnit - 1) ~/ nsPerUnit + 1;
    Simulator.registerAction(end, () => sclLow.put(0));
  }

  void _idle() {
    _state = _State.idle;
    _target = _Target.none;
    _drive(false);
  }

  void _onSda(LogicValueChanged a) {
    final was = _bit(a.previousValue);
    final now = _bit(a.newValue);
    if (now == null) {
      if (_sdaSeen) _violate('X on SDA', 'SDA is ${a.newValue}');
      return;
    }
    _sdaSeen = true;
    if (_selfDrive || was == null) return;
    if (_bit(scl.value) != 1) {
      _min('tHD;DAT', _sclFall, speed.tHdDat);
      _sdaChange = _now;
      return;
    }
    if (was == 1 && now == 0) {
      _min('tBUF', _stop, speed.tBuf);
      _min('tSU;STA', _sclRise, speed.tSuSta);
      _start = _now;
      _startInHigh = true;
      _state = _State.addr;
      _target = _Target.none;
      _bits = 0;
      _shift = 0;
      _drive(false);
    } else if (was == 0 && now == 1) {
      _min('tSU;STO', _sclRise, speed.tSuSto);
      _stop = _now;
      // A new mux setting connects after STOP.
      final p = _pendingControl;
      if (p != null && !_inReset) _control = p;
      _pendingControl = null;
      _idle();
      if (_stuckLeft > 0 && _stuckShows) {
        // One unit past the clock edge, like the stretch release.
        Simulator.registerAction(Simulator.time + 1, () => _drive(true));
      }
    }
  }

  void _onScl(LogicValueChanged a) {
    final was = _bit(a.previousValue);
    final now = _bit(a.newValue);
    if (now == null) {
      if (_sclSeen) _violate('X on SCL', 'SCL is ${a.newValue}');
      return;
    }
    _sclSeen = true;
    if (was == 0 && now == 1) {
      _min('tLOW', _sclFall, speed.tLow);
      final d = _sdaChange;
      final f = _sclFall;
      if (d != null && f != null && d >= f) {
        _min('tSU;DAT', d, speed.tSuDat);
      }
      _sclRise = _now;
      _rise();
    } else if (was == 1 && now == 0) {
      _min('tHIGH', _sclRise, speed.tHigh);
      if (_startInHigh) _min('tHD;STA', _start, speed.tHdSta);
      _startInHigh = false;
      _sclFall = _now;
      if (_stuckLeft > 0 && _stuckShows && --_stuckLeft == 0) _drive(false);
      _fall();
      if (stretchNs > 0 && _state != _State.idle) _stretch();
    }
  }

  void _rise() {
    final d = _bit(sda.value) ?? 1;
    switch (_state) {
      case _State.addr || _State.rx:
        _shift = ((_shift << 1) | d) & 0xFF;
        _bits++;
      case _State.tx:
        _bits++;
      case _State.txAck:
        _masterAck = d == 0;
      case _State.idle || _State.addrAck || _State.rxAck:
        break;
    }
  }

  void _load() {
    if (_target == _Target.mux) {
      _tx = _control;
    } else {
      _tx = _image[_ptr];
      _ptr = (_ptr + 1) & 0xFF;
    }
  }

  void _sendBit(int k) => _drive((_tx >> (7 - k)) & 1 == 0);

  void _fall() {
    switch (_state) {
      case _State.addr:
        if (_bits < 8) return;
        final a = _shift >> 1;
        _read = _shift & 1 == 1;
        final channelOpen = (_control >> muxChannel) & 1 == 1;
        if (!_inReset && a == muxAddr) {
          _target = _Target.mux;
        } else if (!_inReset &&
            channelOpen &&
            mode != I2cSpdMode.absent &&
            a == spdAddr) {
          _target = _Target.spd;
        } else {
          _idle();
          return;
        }
        _state = _State.addrAck;
        _drive(true);
      case _State.addrAck:
        _bits = 0;
        if (_read) {
          _load();
          _state = _State.tx;
          _sendBit(0);
        } else {
          _state = _State.rx;
          _shift = 0;
          _firstData = true;
          _drive(false);
        }
      case _State.rx:
        if (_bits < 8) return;
        if (_target == _Target.mux) {
          _pendingControl = _shift;
        } else if (_firstData) {
          _ptr = _shift;
        }
        _firstData = false;
        _state = _State.rxAck;
        _drive(true);
      case _State.rxAck:
        _state = _State.rx;
        _bits = 0;
        _shift = 0;
        _drive(false);
      case _State.tx:
        if (_bits < 8) {
          _sendBit(_bits);
        } else {
          _state = _State.txAck;
          _drive(false);
        }
      case _State.txAck:
        if (_masterAck) {
          _load();
          _state = _State.tx;
          _bits = 0;
          _sendBit(0);
        } else {
          _idle();
        }
      case _State.idle:
        break;
    }
  }
}
