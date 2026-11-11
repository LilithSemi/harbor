/// DDR3 SPD decoder (JESD21-C Annex K) and CRC16.
library;

import 'ddr3_jedec.dart';

/// CRC-16 used by the SPD image: polynomial 0x1021, start value 0.
int ddr3SpdCrc16(List<int> bytes) {
  var crc = 0;
  for (final b in bytes) {
    crc ^= (b & 0xFF) << 8;
    for (var i = 0; i < 8; i++) {
      crc = (crc & 0x8000) != 0 ? ((crc << 1) ^ 0x1021) : (crc << 1);
      crc &= 0xFFFF;
    }
  }
  return crc;
}

/// Module type, SPD byte 3 bits 3:0.
enum Ddr3ModuleType {
  rdimm(1),
  udimm(2),
  soDimm(3),
  microDimm(4),
  miniRdimm(5),
  miniUdimm(6),
  soRdimm72(8),
  soUdimm72(9),
  soDimm16(12),
  soDimm32(13),
  unknown(-1);

  const Ddr3ModuleType(this.code);
  final int code;

  static Ddr3ModuleType fromCode(int code) {
    for (final t in values) {
      if (t.code == code) return t;
    }
    return unknown;
  }
}

/// Minimum times from an SPD image in ps.
class Ddr3SpdTimings {
  final int tCkMin;
  final int tAaMin;
  final int tWrMin;
  final int tRcdMin;
  final int tRrdMin;
  final int tRpMin;
  final int tRasMin;
  final int tRcMin;
  final int tRfcMin;
  final int tWtrMin;
  final int tRtpMin;
  final int tFawMin;

  /// Supported CAS latencies in ascending order.
  final List<int> casLatencies;

  const Ddr3SpdTimings({
    required this.tCkMin,
    required this.tAaMin,
    required this.tWrMin,
    required this.tRcdMin,
    required this.tRrdMin,
    required this.tRpMin,
    required this.tRasMin,
    required this.tRcMin,
    required this.tRfcMin,
    required this.tWtrMin,
    required this.tRtpMin,
    required this.tFawMin,
    required this.casLatencies,
  });

  /// Timing set at clock period [tCkPs]. CL is the lowest supported value
  /// that meets tAA. Throws [ArgumentError] when [tCkPs] is below tCKmin and
  /// [StateError] when no supported CL meets tAA.
  Ddr3Timings toTimings(int tCkPs, {bool extendedTemp = false}) {
    if (tCkPs < tCkMin) {
      throw ArgumentError.value(tCkPs, 'tCkPs', 'below tCKmin $tCkMin ps');
    }
    final need = (tAaMin + tCkPs - 1) ~/ tCkPs;
    int? cl;
    for (final c in casLatencies) {
      if (c >= need) {
        cl = c;
        break;
      }
    }
    if (cl == null) {
      throw StateError('no supported CL meets tAA $tAaMin ps at $tCkPs ps');
    }
    return Ddr3Timings.derive(
      tCk: tCkPs,
      cl: cl,
      tRcd: tRcdMin,
      tRp: tRpMin,
      tRas: tRasMin,
      tRc: tRcMin,
      tRrd: tRrdMin,
      tFaw: tFawMin,
      tWr: tWrMin,
      tWtr: tWtrMin,
      tRtp: tRtpMin,
      tRfc: tRfcMin,
      tCkeMinGrade: tCkMin,
      extendedTemp: extendedTemp,
    );
  }
}

/// Decoded DDR3 SPD image.
class Ddr3SpdInfo {
  /// CRC stored in bytes 126 and 127.
  final int crcStored;

  /// CRC computed over the covered bytes.
  final int crcComputed;

  /// True when SPD byte 2 says DDR3 SDRAM.
  final bool isDdr3;

  final Ddr3ModuleType moduleType;

  /// Device density, or null when no DDR3 part has the coded density.
  final DdrDensity? density;

  /// Device density in megabits from the code, 0 when the code is unknown.
  final int densityMegabits;

  final int banks;
  final int rowWidth;
  final int colWidth;
  final int ranks;

  /// DRAM device width in bits.
  final int deviceWidth;

  /// Primary bus width in bits.
  final int busWidth;

  /// ECC bits on the bus, 0 or 8.
  final int eccBits;

  /// True when the module runs at 1.5 V.
  final bool supports1v5;

  /// True when the module runs at 1.35 V.
  final bool supports1v35;

  /// Module part number with trailing blanks removed.
  final String partNumber;

  /// Times, or null when the timebase bytes are zero.
  final Ddr3SpdTimings? timings;

  const Ddr3SpdInfo._({
    required this.crcStored,
    required this.crcComputed,
    required this.isDdr3,
    required this.moduleType,
    required this.density,
    required this.densityMegabits,
    required this.banks,
    required this.rowWidth,
    required this.colWidth,
    required this.ranks,
    required this.deviceWidth,
    required this.busWidth,
    required this.eccBits,
    required this.supports1v5,
    required this.supports1v35,
    required this.partNumber,
    required this.timings,
  });

  /// True when the stored CRC matches the image.
  bool get crcOk => crcStored == crcComputed;

  /// Module capacity in bytes.
  int get capacityBytes =>
      densityMegabits * 1024 * 1024 ~/ 8 * (busWidth ~/ deviceWidth) * ranks;

  /// Decodes the first 128 bytes of [bytes]. Throws [FormatException] when
  /// fewer than 128 bytes are given. A damaged image decodes without an
  /// error, so callers must check [crcOk] and [isDdr3].
  static Ddr3SpdInfo decode(List<int> bytes) {
    if (bytes.length < 128) {
      throw FormatException('SPD image has ${bytes.length} bytes, need 128');
    }
    int b(int i) => bytes[i] & 0xFF;
    final covered = (b(0) & 0x80) != 0 ? 117 : 126;
    final stored = b(126) | (b(127) << 8);
    final computed = ddr3SpdCrc16(bytes.sublist(0, covered));

    final densityCode = b(4) & 0xF;
    final megabits = densityCode <= 6 ? 256 << densityCode : 0;
    final pn = String.fromCharCodes(
      bytes.length >= 146
          ? bytes
                .sublist(128, 146)
                .map((c) => (c & 0xFF) == 0 ? 0x20 : c & 0x7F)
          : const <int>[],
    ).trimRight();

    return Ddr3SpdInfo._(
      crcStored: stored,
      crcComputed: computed,
      isDdr3: b(2) == 0x0B,
      moduleType: Ddr3ModuleType.fromCode(b(3) & 0xF),
      density: DdrDensity.fromSpdCode(densityCode),
      densityMegabits: megabits,
      banks: 1 << (3 + ((b(4) >> 4) & 0x7)),
      rowWidth: 12 + ((b(5) >> 3) & 0x7),
      colWidth: 9 + (b(5) & 0x7),
      ranks: 1 + ((b(7) >> 3) & 0x7),
      deviceWidth: 4 << (b(7) & 0x7),
      busWidth: 8 << (b(8) & 0x7),
      eccBits: ((b(8) >> 3) & 0x3) == 1 ? 8 : 0,
      supports1v5: (b(6) & 0x1) == 0,
      supports1v35: (b(6) & 0x2) != 0,
      partNumber: pn,
      timings: _decodeTimings(b),
    );
  }

  static Ddr3SpdTimings? _decodeTimings(int Function(int) b) {
    final mtbDiv = b(11);
    final ftbDividend = b(9) >> 4;
    final ftbDivisor = b(9) & 0xF;
    if (b(10) == 0 || mtbDiv == 0 || ftbDivisor == 0) return null;
    int mtb(int count) => (count * 1000 * b(10) / mtbDiv).round();
    int signed(int v) => v >= 128 ? v - 256 : v;
    int withFtb(int mtbCount, int fineByte) =>
        (mtbCount * 1000 * b(10) / mtbDiv +
                signed(fineByte) * ftbDividend / ftbDivisor)
            .round();

    final cl = <int>[];
    final mask = b(14) | (b(15) << 8);
    for (var i = 0; i < 15; i++) {
      if ((mask >> i) & 1 == 1) cl.add(4 + i);
    }
    return Ddr3SpdTimings(
      tCkMin: withFtb(b(12), b(34)),
      tAaMin: withFtb(b(16), b(35)),
      tWrMin: mtb(b(17)),
      tRcdMin: withFtb(b(18), b(36)),
      tRrdMin: mtb(b(19)),
      tRpMin: withFtb(b(20), b(37)),
      tRasMin: mtb(((b(21) & 0xF) << 8) | b(22)),
      tRcMin: withFtb(((b(21) >> 4) << 8) | b(23), b(38)),
      tRfcMin: mtb((b(25) << 8) | b(24)),
      tWtrMin: mtb(b(26)),
      tRtpMin: mtb(b(27)),
      tFawMin: mtb(((b(28) & 0xF) << 8) | b(29)),
      casLatencies: cl,
    );
  }
}
