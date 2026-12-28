import '../../bus/port/fabric_kind.dart';
import '../../bus/axi4/axi4_exclusive.dart' show HarborAxi4Exclusive;
import '../../bus/bus.dart' show BusAddressRange;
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

  /// Harts that the CLINT serves.
  int get hartCount;

  /// PLIC contexts of the SoC.
  int get interruptContexts;

  /// ID width and exclusive monitor of the memory bus, see
  /// `HarborSoC.memoryBusShape`.
  int get memoryIdWidth;
  HarborAxi4Exclusive? get memoryExclusive;

  /// Requests that a DMA master keeps in flight. Wishbone takes one request
  /// at a time, so the default is 1 there and 4 on the other fabrics.
  int get dmaOutstanding;

  /// Beats of one DMA burst.
  int get dmaBurstBeats;

  /// Address ranges that the DMA masters must reach, null when not known.
  List<BusAddressRange>? get dmaTargetRanges;

  /// The registered device of [type], or null when the context has no set.
  HarborDevice? deviceFor(String type);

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
    int hartCount = 1,
    int interruptContexts = 1,
    int memoryIdWidth = 1,
    HarborAxi4Exclusive? memoryExclusive,
    int? dmaOutstanding,
    int dmaBurstBeats = 16,
    List<BusAddressRange>? dmaTargetRanges,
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
    hartCount: hartCount,
    interruptContexts: interruptContexts,
    memoryIdWidth: memoryIdWidth,
    memoryExclusive: memoryExclusive,
    dmaOutstanding: dmaOutstanding,
    dmaBurstBeats: dmaBurstBeats,
    dmaTargetRanges: dmaTargetRanges,
    devices: devices,
  );

  /// Builds a context from option strings. [board] goes through
  /// [HarborBoard.get]. With [board] and no [target], the target is the
  /// FPGA part of the board. With both, an FPGA [target] must have the
  /// vendor family, device and package of the board, else [ArgumentError].
  /// The speed grade and the toolchain are not compared. A simulation
  /// [target] goes with any board.
  ///
  /// Each of [clocks] is `name=hz`, and [oscillator] is `hz`. A frequency is
  /// decimal Hz, with an optional `K`, `M` or `G` suffix (1e3, 1e6, 1e9).
  factory HarborDeviceContext.fromStrings({
    String? board,
    String? target,
    required int fabricHz,
    List<String> clocks = const [],
    String? oscillator,
    HarborFabricKind fabric = HarborFabricKind.wishbone,
    int? busAddressWidth,
    int? busDataWidth,
    int hartCount = 1,
    int interruptContexts = 1,
    int memoryIdWidth = 1,
    HarborAxi4Exclusive? memoryExclusive,
    int? dmaOutstanding,
    int dmaBurstBeats = 16,
    List<BusAddressRange>? dmaTargetRanges,
  }) {
    final boardValue = board == null ? null : HarborBoard.get(board);
    var targetValue = target == null
        ? null
        : HarborDeviceTarget.parse(target, frequency: fabricHz);
    if (boardValue != null) {
      if (targetValue == null) {
        targetValue = boardValue.fpgaTarget(
          pins: const [],
          frequency: fabricHz,
        );
      } else if (targetValue is HarborFpgaTarget) {
        _checkBoardPart(boardValue, targetValue);
      }
    }
    final clockMap = <String, int>{};
    for (final entry in clocks) {
      final eq = entry.indexOf('=');
      final name = eq < 0 ? entry : entry.substring(0, eq);
      if (!RegExp(r'^[a-z][a-z0-9_]*$').hasMatch(name)) {
        throw ArgumentError.value(
          entry,
          'clocks',
          'the clock name "$name" must match [a-z][a-z0-9_]*',
        );
      }
      if (eq < 0) {
        throw ArgumentError.value(entry, 'clocks', 'want name=hz');
      }
      if (clockMap.containsKey(name)) {
        throw ArgumentError.value(entry, 'clocks', 'the clock $name is twice');
      }
      clockMap[name] = _parseHz(entry.substring(eq + 1), 'clock $name');
    }
    return HarborDeviceContext.fromValues(
      board: boardValue,
      target: targetValue,
      fabricHz: fabricHz,
      clocks: clockMap,
      oscillatorHz: oscillator == null
          ? null
          : _parseHz(oscillator, 'oscillator'),
      fabric: fabric,
      busAddressWidth: busAddressWidth,
      busDataWidth: busDataWidth,
      hartCount: hartCount,
      interruptContexts: interruptContexts,
      memoryIdWidth: memoryIdWidth,
      memoryExclusive: memoryExclusive,
      dmaOutstanding: dmaOutstanding,
      dmaBurstBeats: dmaBurstBeats,
      dmaTargetRanges: dmaTargetRanges,
    );
  }
}

String _family(HarborFpgaVendor vendor) => switch (vendor) {
  HarborFpgaVendor.vivado || HarborFpgaVendor.openXc7 => 'xilinx',
  _ => vendor.name,
};

void _checkBoardPart(HarborBoard board, HarborFpgaTarget target) {
  if (_family(board.vendor) != _family(target.vendor) ||
      board.device.toLowerCase() != target.device.toLowerCase() ||
      board.package.toLowerCase() != target.package.toLowerCase()) {
    throw ArgumentError.value(
      target.name,
      'target',
      'is not the part of board ${board.name} '
          '(${board.device}, ${board.package})',
    );
  }
}

int _parseHz(String text, String what) {
  final match = RegExp(r'^([0-9]+)([KMG]?)$').firstMatch(text);
  final digits = match == null ? null : int.tryParse(match[1]!);
  final hz = digits == null
      ? 0
      : digits *
            switch (match![2]) {
              'K' => 1000,
              'M' => 1000000,
              'G' => 1000000000,
              _ => 1,
            };
  if (hz <= 0) {
    throw ArgumentError.value(
      text,
      what,
      'is not a frequency. Use decimal Hz with an optional K, M or G suffix.',
    );
  }
  return hz;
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
  final int hartCount;
  @override
  final int interruptContexts;
  @override
  final int memoryIdWidth;
  @override
  final HarborAxi4Exclusive? memoryExclusive;
  @override
  final int dmaOutstanding;
  @override
  final int dmaBurstBeats;
  @override
  final List<BusAddressRange>? dmaTargetRanges;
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
    this.hartCount = 1,
    this.interruptContexts = 1,
    this.memoryIdWidth = 1,
    this.memoryExclusive,
    int? dmaOutstanding,
    this.dmaBurstBeats = 16,
    this.dmaTargetRanges,
    this.devices = const [],
  }) : _fabricHz = fabricHz,
       _clocks = Map.unmodifiable(clocks),
       dmaOutstanding =
           dmaOutstanding ?? (fabric == HarborFabricKind.wishbone ? 1 : 4),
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
  HarborDevice? deviceFor(String type) => null;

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
