/// I2C bus model for tests: a PCA9548 style 8-channel mux and a DDR3 SPD
/// EEPROM on one of its channels. It listens to the bus lines in simulation
/// and pulls SDA low through [I2cSpdModel.sdaLow].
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

enum _State { idle, addr, addrAck, rx, rxAck, tx, txAck }

enum _Target { none, mux, spd }

/// Open drain: the bench resolves `sda` as the wired-AND of the master and
/// [sdaLow], for example `sda <= ~(masterSdaLow | model.sdaLow)`. The model
/// does not stretch SCL.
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

  /// High pulls SDA low.
  final Logic sdaLow = Logic(name: 'spd_model_sda_low');

  final List<int> _image;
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

  I2cSpdModel({
    required this.scl,
    required this.sda,
    this.muxResetN,
    required List<int> image,
    this.muxAddr = 0x74,
    this.spdAddr = 0x50,
    required this.muxChannel,
    this.mode = I2cSpdMode.good,
  }) : _image = List<int>.generate(
         256,
         (i) => i < image.length ? image[i] & 0xFF : 0xFF,
       ) {
    if (mode == I2cSpdMode.badCrc) _image[126] ^= 0xFF;
    sdaLow.put(0);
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
    return r != null && r.value.toBool() != true;
  }

  static int? _bit(LogicValue v) => v.isValid ? v.toInt() : null;

  void _drive(bool low) => sdaLow.put(low ? 1 : 0);

  void _idle() {
    _state = _State.idle;
    _target = _Target.none;
    _drive(false);
  }

  void _onSda(LogicValueChanged a) {
    if (_bit(scl.value) != 1) return;
    final was = _bit(a.previousValue);
    final now = _bit(a.newValue);
    if (was == 1 && now == 0) {
      _state = _State.addr;
      _target = _Target.none;
      _bits = 0;
      _shift = 0;
      _drive(false);
    } else if (was == 0 && now == 1) {
      // A new mux setting connects after STOP.
      final p = _pendingControl;
      if (p != null && !_inReset) _control = p;
      _pendingControl = null;
      _idle();
    }
  }

  void _onScl(LogicValueChanged a) {
    final was = _bit(a.previousValue);
    final now = _bit(a.newValue);
    if (was == 0 && now == 1) {
      _rise();
    } else if (was == 1 && now == 0) {
      _fall();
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
