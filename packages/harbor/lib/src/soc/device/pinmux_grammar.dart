import 'package:rohd_bridge/rohd_bridge.dart';

import '../../peripherals/pinmux.dart';
import 'device.dart';
import 'device_context.dart';

/// One entry of a `mux` value: pads [first] to [last] of bank [bank] take
/// the pin source [port] of the device named [device].
class HarborMuxEntry {
  final String text;
  final int bank;
  final int first;
  final int last;
  final String device;
  final String port;

  const HarborMuxEntry(
    this.text, {
    required this.bank,
    required this.first,
    required this.last,
    required this.device,
    required this.port,
  });

  int get length => last - first + 1;
}

final _entryRe = RegExp(
  r'^(?:b([0-9]+)\.)?([0-9]+)(?:-([0-9]+))?@('
  '$harborDeviceNamePattern'
  r')\.([A-Za-z_][A-Za-z0-9_]*)$',
);
final _emptyRe = RegExp(r'^(?:b[0-9]+\.)?(?:-[0-9]*|[0-9]*-)@');
final _banksRe = RegExp(r'^[0-9]+(?:\+[0-9]+)*$');

/// The pad counts of a `banks` value, such as `8+24`. Null when the text is
/// not valid.
List<int>? harborParseBanks(String text) {
  if (!_banksRe.hasMatch(text)) return null;
  final counts = [for (final t in text.split('+')) int.parse(t)];
  return counts.any((c) => c < 1) ? null : counts;
}

/// Parses a `mux` value: entries `[b<bank>.]<pad>[-<pad>]@<device>.<port>`
/// joined by `+`. A host with more than one bank needs the bank prefix.
(List<HarborMuxEntry>, List<String>) harborParseMux(
  String text, {
  required int bankCount,
}) {
  final entries = <HarborMuxEntry>[];
  final issues = <String>[];
  for (final t in text.split('+')) {
    final m = _entryRe.firstMatch(t);
    if (m == null) {
      issues.add(
        _emptyRe.hasMatch(t)
            ? "'$t' has an empty range"
            : "'$t' is not [b<bank>.]<pad>[-<pad>]@<device>.<port>",
      );
      continue;
    }
    if (m[1] == null && bankCount > 1) {
      issues.add("'$t' needs a bank prefix, the host has $bankCount banks");
      continue;
    }
    final first = int.parse(m[2]!);
    final last = m[3] == null ? first : int.parse(m[3]!);
    if (last < first) {
      issues.add("'$t' has a reversed range");
      continue;
    }
    entries.add(
      HarborMuxEntry(
        t,
        bank: m[1] == null ? 0 : int.parse(m[1]!),
        first: first,
        last: last,
        device: m[4]!,
        port: m[5]!,
      ),
    );
  }
  return (entries, issues);
}

/// The pin source [port] of the device named [device] in [ctx]. The text is
/// an issue when there is no such source.
(HarborPinSource?, String?) harborFindPinSource(
  HarborDeviceContext ctx,
  String device,
  String port,
) {
  final spec = ctx.devices.where((d) => d.name == device).firstOrNull;
  if (spec == null) return (null, "no device named '$device'");
  final type = ctx.deviceFor(spec.type);
  final src = type?.pinSources(spec).where((s) => s.port == port).firstOrNull;
  if (src == null) return (null, "'$device' has no pin source '$port'");
  return (src, null);
}

/// The signal name of bit [bit] of a pin source.
String harborPinSignalName(String device, HarborPinSource src, int bit) =>
    src.width == 1 ? '$device.${src.port}' : '$device.${src.port}[$bit]';

/// The banks of [entries] on banks of [bankSizes] pads, and the device, port
/// and bit of each signal name. Each entry adds the next function to each
/// of its pads. A source that is not found is a [StateError]. [hosted]
/// gives banks with a host.
({List<HarborPinmuxBank> banks, Map<String, (String, String, int)> bits})
harborMuxBanks(
  List<HarborMuxEntry> entries,
  List<int> bankSizes,
  HarborDeviceContext ctx, {
  bool hosted = true,
}) {
  final fns = [for (final _ in bankSizes) <HarborPinFunction>[]];
  final bits = <String, (String, String, int)>{};
  for (final e in entries) {
    final (src, why) = harborFindPinSource(ctx, e.device, e.port);
    if (src == null) throw StateError("'${e.text}': $why");
    for (var i = 0; i < e.length; i++) {
      final name = harborPinSignalName(e.device, src, i);
      bits[name] = (e.device, e.port, i);
      fns[e.bank].add(
        src.isInput
            ? HarborPinFunction.input(
                e.first + i,
                name,
                idle: (src.idle >> i) & 1,
              )
            : HarborPinFunction.output(e.first + i, name, hasOe: src.hasOe),
      );
    }
  }
  return (
    banks: [
      for (final (b, n) in bankSizes.indexed)
        HarborPinmuxBank(n, functions: fns[b], hosted: hosted),
    ],
    bits: bits,
  );
}

/// The device inputs that the `mux` of [spec] uses, as `device.port`.
Set<String> _muxInputs(HarborDeviceSpec spec, HarborDeviceContext ctx) {
  final text = spec.values['mux'];
  if (text is! String) return const {};
  final (entries, _) = harborParseMux(text, bankCount: 1);
  return {
    for (final e in entries)
      if (harborFindPinSource(ctx, e.device, e.port).$1?.isInput ?? false)
        '${e.device}.${e.port}',
  };
}

/// The issues of the `mux` value [mux] of host [spec] with banks of
/// [bankSizes] pads and room for [funcRegisters] FUNC registers. With no
/// [hosted] banks, a pad with no function is an issue.
List<HarborDeviceIssue> harborMuxIssues(
  HarborDeviceSpec spec,
  HarborDeviceContext ctx, {
  required String mux,
  required List<int> bankSizes,
  required int funcRegisters,
  bool hosted = true,
}) {
  final issues = <HarborDeviceIssue>[];
  void add(String m) => issues.add(spec.issue(m, key: 'mux'));
  final (entries, bad) = harborParseMux(mux, bankCount: bankSizes.length);
  bad.forEach(add);
  final good = <HarborMuxEntry>[];
  final seen = <(int, int, String)>{};
  for (final e in entries) {
    if (e.bank >= bankSizes.length) {
      add("'${e.text}' names bank ${e.bank}, the host has ${bankSizes.length}");
      continue;
    }
    if (e.last >= bankSizes[e.bank]) {
      add(
        "'${e.text}' pad ${e.last} is outside the ${bankSizes[e.bank]} pads "
        'of bank ${e.bank}',
      );
      continue;
    }
    final (src, why) = harborFindPinSource(ctx, e.device, e.port);
    if (src == null) {
      add("'${e.text}': $why");
      continue;
    }
    if (src.width != e.length) {
      add(
        "'${e.text}': ${e.device}.${e.port} is ${src.width} bits wide, the "
        'range has ${e.length} pads',
      );
      continue;
    }
    final pad = '${e.device}_${e.port}';
    final bound = !src.isInput
        ? null
        : [
            pad,
            for (var i = 0; i < src.width; i++) '$pad[$i]',
          ].where((k) => ctx.board?.pins.containsKey(k) ?? false).firstOrNull;
    if (bound != null) {
      add(
        "'${e.text}': the board binds the pad $bound, a muxed input has no "
        'pad of its own',
      );
      continue;
    }
    var twice = false;
    for (var i = 0; i < e.length; i++) {
      final key = (e.bank, e.first + i, harborPinSignalName(e.device, src, i));
      if (!seen.add(key)) twice = true;
    }
    if (twice) {
      add("'${e.text}' gives a pad the same source two times");
      continue;
    }
    good.add(e);
  }
  if (issues.isNotEmpty) return issues;

  final banks = harborMuxBanks(good, bankSizes, ctx, hosted: hosted).banks;
  if (!hosted) {
    for (final (b, bank) in banks.indexed) {
      for (var j = 0; j < bank.padCount; j++) {
        if (bank.functionsOf(j).isEmpty)
          add('pad $j of bank $b has no function');
      }
    }
  }
  final need = banks.fold(0, (n, b) => n + b.registerCount);
  if (need > funcRegisters) {
    add('needs $need FUNC registers, the window has space for $funcRegisters');
  }

  final mine = _muxInputs(spec, ctx);
  for (final other in ctx.devices) {
    if (other.name == spec.name) break;
    for (final i in _muxInputs(other, ctx).intersection(mine)) {
      add("input '$i' is also in the mux of ${other.name}");
    }
  }
  return issues;
}

/// The pinmux links of a host [m] with [signals] in port order, and the
/// device, port and bit of each signal name in [bits].
List<HarborPinmuxLink> harborPinmuxLinks(
  BridgeModule m,
  List<HarborPinFunction> signals,
  Map<String, (String, String, int)> bits,
) => [
  for (final (k, s) in signals.indexed)
    HarborPinmuxLink(
      bits[s.name]!.$1,
      bits[s.name]!.$2,
      bits[s.name]!.$3,
      s.isInput ? m.output('fn_in_$k') : m.input('fn_out_$k').srcConnection!,
      hostOe: s.hasOe ? m.input('fn_oe_$k').srcConnection! : null,
    ),
];

/// The `validate` of a `banks` param.
String? harborBanksValid(Object v, HarborDeviceContext ctx) =>
    harborParseBanks(v as String) == null
    ? "'$v' is not pad counts joined by +"
    : null;
