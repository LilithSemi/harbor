import '../../bus/port/fabric_kind.dart';
import '../board.dart';
import '../target.dart';
import 'device.dart';

/// The SoC facts a device reads while it checks and builds.
abstract interface class HarborDeviceContext {
  HarborBoard? get board;
  HarborDeviceTarget? get target;

  /// Frequency of a clock domain. A null domain is the fabric clock.
  /// Throws [ArgumentError] on an unknown name.
  int clockHz(String? domain);

  int get oscillatorHz;
  Iterable<HarborDeviceSpec> get devices;
  HarborFabricKind get fabric;
  int? get busAddressWidth;
  int? get busDataWidth;

  /// The oscillator is the board value when [board] is given. An explicit
  /// [oscillatorHz] that differs is an [ArgumentError]. Without a board it
  /// is the explicit value, else [fabricHz].
  factory HarborDeviceContext.fromValues({
    HarborBoard? board,
    HarborDeviceTarget? target,
    required int fabricHz,
    Map<String, int> clocks = const {},
    int? oscillatorHz,
    HarborFabricKind fabric = HarborFabricKind.wishbone,
    int? busAddressWidth,
    int? busDataWidth,
    Iterable<HarborDeviceSpec> devices = const [],
  }) => _ValuesContext(
    board: board,
    target: target,
    fabricHz: fabricHz,
    clocks: clocks,
    oscillatorHz: oscillatorHz,
    fabric: fabric,
    busAddressWidth: busAddressWidth,
    busDataWidth: busDataWidth,
    devices: devices,
  );
}

class _ValuesContext implements HarborDeviceContext {
  @override
  final HarborBoard? board;
  @override
  final HarborDeviceTarget? target;
  @override
  final HarborFabricKind fabric;
  @override
  final int? busAddressWidth;
  @override
  final int? busDataWidth;
  @override
  final Iterable<HarborDeviceSpec> devices;
  @override
  final int oscillatorHz;

  final int _fabricHz;
  final Map<String, int> _clocks;

  _ValuesContext({
    this.board,
    this.target,
    required int fabricHz,
    Map<String, int> clocks = const {},
    int? oscillatorHz,
    this.fabric = HarborFabricKind.wishbone,
    this.busAddressWidth,
    this.busDataWidth,
    this.devices = const [],
  }) : _fabricHz = fabricHz,
       _clocks = Map.unmodifiable(clocks),
       oscillatorHz = _oscillator(board, oscillatorHz, fabricHz);

  static int _oscillator(HarborBoard? board, int? explicit, int fabricHz) {
    if (board == null) return explicit ?? fabricHz;
    if (explicit != null && explicit != board.oscillatorHz) {
      throw ArgumentError.value(
        explicit,
        'oscillatorHz',
        'the board ${board.name} has ${board.oscillatorHz} Hz',
      );
    }
    return board.oscillatorHz;
  }

  @override
  int clockHz(String? domain) {
    if (domain == null) return _fabricHz;
    final hz = _clocks[domain];
    if (hz == null) {
      throw ArgumentError.value(domain, 'domain', 'unknown clock domain');
    }
    return hz;
  }
}
