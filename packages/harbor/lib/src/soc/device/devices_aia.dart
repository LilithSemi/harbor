import '../../bus/bus.dart' show BusAddressRange;
import '../../peripherals/aplic.dart';
import '../../peripherals/imsic.dart';
import '../harbor_soc.dart';
import '../interrupt_routing.dart';
import 'device.dart';
import 'device_context.dart';
import 'devices_simple.dart' show HarborPlicDevice;

String _hex(int v) => '0x${v.toRadixString(16)}';

/// The [HarborImsic] of the SoC, added with [HarborSoCImsic.addImsic]. The
/// address is the base of the supervisor files, and `mbase` is the base of
/// the machine files. Each hart of the context has one file at each level.
class HarborImsicDevice extends HarborDevice {
  @override
  String get type => 'imsic';
  @override
  List<HarborDeviceParam> get params => const [
    HarborDeviceParam.flag(
      'machine',
      doc: 'Each hart also has a machine file. An APLIC in MSI mode needs it.',
      defaultValue: true,
    ),
    HarborDeviceParam.integer(
      'mbase',
      doc: 'Base address of the machine files. Necessary with machine files.',
    ),
    HarborDeviceParam.integer(
      'ids',
      doc: 'Interrupt identities in each file, one less than a multiple of 64.',
      defaultValue: 63,
      min: 63,
      max: 2047,
      validate: _idsValid,
    ),
    HarborDeviceParam.integer(
      'guest-bits',
      doc: 'Guest index bits in the address of a supervisor file.',
      defaultValue: 0,
      min: 0,
      max: 7,
    ),
    HarborDeviceParam.integer(
      'xlen',
      doc: 'Width of the CSR port data, 32 or 64.',
      defaultValue: 64,
      validate: _xlenValid,
    ),
    HarborDeviceParam.enumeration(
      'ports',
      doc:
          'Where the CSR ports of the harts go. top makes SoC top ports, '
          'internal gives nets for a core in the SoC, see '
          'HarborSoC.imsicHarts.',
      allowed: ['top', 'internal'],
      defaultValue: 'top',
    ),
    HarborDeviceParam.flag(
      'same-clock',
      doc: 'The CSR ports are on the fabric clock, with no crossing.',
    ),
  ];

  static String? _idsValid(Object v, HarborDeviceContext ctx) =>
      ((v as int) + 1) % 64 == 0
      ? null
      : '$v is not one less than a multiple '
            'of 64';

  static String? _xlenValid(Object v, HarborDeviceContext ctx) =>
      v == 32 || v == 64 ? null : '$v is not 32 or 64';

  static int _hartBits(HarborDeviceContext ctx) =>
      HarborImsic.defaultHartIndexBits(ctx.hartCount);

  static int _sSize(Map<String, Object?> values, HarborDeviceContext ctx) =>
      1 << (_hartBits(ctx) + 12 + (values['guest-bits'] as int));

  static BusAddressRange? _mRange(
    HarborDeviceSpec spec,
    HarborDeviceContext ctx,
  ) {
    final m = spec.get<int?>('mbase');
    if (m == null || !spec.get<bool>('machine')) return null;
    return BusAddressRange(m, 1 << (_hartBits(ctx) + HarborImsic.mStrideBits));
  }

  @override
  int? sizeFor(Map<String, Object?> values, HarborDeviceContext ctx) =>
      _sSize(values, ctx);

  @override
  List<HarborDeviceIssue> check(
    HarborDeviceSpec spec,
    HarborDeviceContext ctx,
  ) {
    final machine = spec.get<bool>('machine');
    final mBase = spec.get<int?>('mbase');
    final sSize = _sSize(spec.values, ctx);
    final s = BusAddressRange(spec.address!, sSize);
    final m = _mRange(spec, ctx);
    final width = ctx.busAddressWidth;
    final first = ctx.devices.where((d) => d.type == type).firstOrNull;
    return [
      // check sees no master, so the width must come from the context.
      if (width == null)
        spec.issue('needs the fabric address width in the context'),
      if (first != null && first.name != spec.name)
        spec.issue('a SoC takes one imsic, ${first.name} is first'),
      if (machine && mBase == null)
        spec.issue('is necessary with machine files', key: 'mbase'),
      if (!machine && mBase != null)
        spec.issue('must not be given without machine files', key: 'mbase'),
      if (spec.size != null && spec.size != sSize)
        spec.issue(
          'the supervisor files take ${_hex(sSize)} bytes',
          key: 'size',
        ),
      for (final (key, r) in [('address', s), if (m != null) ('mbase', m)]) ...[
        if (r.start % r.size != 0)
          spec.issue('must be aligned to ${_hex(r.size)}', key: key),
        if (width != null && width < 64 && r.end > 1 << width)
          spec.issue('does not fit the $width-bit fabric address', key: key),
      ],
      if (m != null && m.start < s.end && s.start < m.end)
        spec.issue(
          'the machine files overlap the supervisor files',
          key: 'mbase',
        ),
      if (m != null)
        for (final d in ctx.devices)
          if (d.name != spec.name &&
              d.address != null &&
              d.size != null &&
              d.address! < m.end &&
              m.start < d.address! + d.size!)
            spec.issue('the machine files overlap ${d.name}', key: 'mbase'),
      if (spec.get<String>('ports') == 'internal' &&
          !spec.get<bool>('same-clock'))
        spec.issue(
          'internal ports need same-clock, the device has no core clock',
          key: 'ports',
        ),
    ];
  }

  @override
  HarborDeviceParts build(HarborDeviceSpec spec, HarborDeviceContext ctx) {
    final machine = spec.get<bool>('machine');
    final top = spec.get<String>('ports') == 'top';
    final sameClock = spec.get<bool>('same-clock');
    final name = spec.name;
    return HarborDeviceParts(
      extra: (soc) => soc.addImsic(
        harts: ctx.hartCount,
        sBase: spec.address!,
        mBase: machine ? spec.get<int>('mbase') : null,
        levels: machine
            ? HarborImsicLevels.supervisorAndMachine
            : HarborImsicLevels.supervisor,
        identities: spec.get<int>('ids'),
        xlen: spec.get<int>('xlen'),
        guestIndexBits: spec.get<int>('guest-bits'),
        ports: top ? HarborImsicPorts.top : HarborImsicPorts.internal,
        sameClock: sameClock,
        fabricAddressWidth: ctx.busAddressWidth,
        name: name,
      ),
      // The APLIC device takes this IMSIC after all devices are added.
      extraAtPosition: true,
      extraPorts: [
        if (top && !sameClock) '${name}_core_clk',
        for (var h = 0; h < ctx.hartCount; h++) ...[
          if (top) ...[
            for (final p in [
              'req_valid',
              'req_ready',
              'req_level',
              'req_op',
              'req_isel',
              'req_wdata',
              'resp_valid',
              'resp_ready',
              'resp_rdata',
              'resp_illegal',
              'core_reset',
              'seip',
              if (machine) 'meip',
            ])
              'csr${h}_$p',
          ],
          '${name}_csr${h}_dropped_count',
        ],
        for (final c in [
          'ignored_msi_count',
          'illegal_csr_count',
          'aborted_csr_count',
          'put_back_count',
        ])
          '${name}_$c',
      ],
    );
  }
}

/// A [HarborAplic] for the harts of the context. In MSI mode it sends its
/// MSIs to the files of the imsic device, and its MSI master joins the SoC.
class HarborAplicDevice extends HarborDevice {
  @override
  String get type => 'aplic';
  @override
  List<HarborDeviceParam> get params => const [
    HarborDeviceParam.integer(
      'sources',
      doc:
          'Count of source inputs, with source 0 reserved. The default has '
          'one source for each interrupt line of the devices.',
      min: 2,
      max: 1024,
      defaultFrom: _sources,
    ),
    HarborDeviceParam.enumeration(
      'mode',
      doc:
          'Delivery mode. msi writes to the imsic files, direct has wires to '
          'the harts.',
      allowed: ['msi', 'direct'],
      defaultValue: 'msi',
    ),
    HarborDeviceParam.flag(
      'supervisor',
      doc: 'The APLIC has a supervisor domain for the OS.',
      defaultValue: true,
    ),
    HarborDeviceParam.flag(
      'delegate',
      doc:
          'The reset value of the sourcecfg D bits. The device tree always '
          'delegates every source to the supervisor domain, and the machine '
          'firmware writes the D bits again from it.',
      defaultValue: true,
    ),
  ];

  static int _sources(HarborDeviceContext ctx) {
    final n = HarborPlicDevice.sourcesFor(ctx);
    return n < 2 ? 2 : n;
  }

  static bool _msi(Map<String, Object?> values) => values['mode'] == 'msi';

  @override
  int? sizeFor(Map<String, Object?> values, HarborDeviceContext ctx) {
    final domain = _msi(values) ? 0x4000 : 0x8000;
    return values['supervisor'] == true ? 2 * domain : domain;
  }

  @override
  List<HarborDeviceIssue> check(
    HarborDeviceSpec spec,
    HarborDeviceContext ctx,
  ) {
    final msi = _msi(spec.values);
    final region = sizeFor(spec.values, ctx)!;
    final sources = spec.get<int>('sources');
    final aw = ctx.busAddressWidth;
    final lines = HarborPlicDevice.sourcesFor(ctx);
    final devices = ctx.devices;
    final first = devices.where((d) => d.type == type).firstOrNull;
    final plic = devices.where((d) => d.type == 'plic').firstOrNull;
    final imsic = devices.where((d) => d.type == 'imsic').firstOrNull;
    return [
      if (spec.size != null && spec.size != region)
        spec.issue('the domains take ${_hex(region)} bytes', key: 'size'),
      if (spec.address! % region != 0)
        spec.issue('must be aligned to ${_hex(region)}', key: 'address'),
      if (!msi && ctx.hartCount > HarborAplic.maxDirectHarts)
        spec.issue(
          'direct mode takes at most ${HarborAplic.maxDirectHarts} harts',
          key: 'mode',
        ),
      if (msi && aw != null && (aw < 13 || aw > 56))
        spec.issue('msi mode needs a fabric address width of 13 to 56 bits'),
      if (msi && (ctx.busDataWidth ?? 32) < 32)
        spec.issue('msi mode needs a fabric data width of 32 or more'),
      if (devices.isNotEmpty) ...[
        if (first != null && first.name != spec.name)
          spec.issue('a SoC takes one aplic, ${first.name} is first'),
        if (plic != null)
          spec.issue(
            'a SoC takes a plic or an aplic, ${plic.name} is also in the set',
          ),
        if (msi && imsic == null)
          spec.issue('msi mode needs an imsic device', key: 'mode'),
        if (msi && imsic != null && !imsic.get<bool>('machine'))
          spec.issue(
            'msi mode needs the machine files of ${imsic.name}',
            key: 'mode',
          ),
        if (lines > sources)
          spec.issue(
            'the devices need $lines sources with source 0',
            key: 'sources',
          ),
      ],
    ];
  }

  @override
  HarborDeviceParts build(HarborDeviceSpec spec, HarborDeviceContext ctx) {
    final supervisor = spec.get<bool>('supervisor');
    final delegate = spec.get<bool>('delegate');
    if (!_msi(spec.values)) {
      return HarborDeviceParts(
        peripheral: HarborAplic(
          baseAddress: spec.address!,
          sources: spec.get<int>('sources'),
          harts: ctx.hartCount,
          direct: HarborAplicDirectConfig(
            supervisor: supervisor,
            resetDelegated: delegate,
          ),
          fabricKind: ctx.fabric,
          name: spec.name,
        ),
      );
    }
    return HarborDeviceParts(
      extra: (soc) {
        final imsics = soc.peripherals.whereType<HarborImsic>().toList();
        if (imsics.length != 1) {
          throw StateError(
            '${spec.name}: msi mode needs one IMSIC in the SoC, it has '
            '${imsics.length}',
          );
        }
        final imsic = imsics.single;
        final aplic = HarborAplic(
          baseAddress: spec.address!,
          sources: spec.get<int>('sources'),
          harts: ctx.hartCount,
          delivery: HarborAplicDelivery.msi,
          msi: HarborAplicMsiConfig.forImsic(
            imsic,
            supervisor: supervisor,
            resetDelegated: delegate,
            dataWidth: ctx.busDataWidth ?? 32,
          ),
          fabricKind: ctx.fabric,
          name: spec.name,
        );
        soc.addPeripheral(aplic);
        HarborInterruptRouting.aia(
          aplic: aplic,
          imsic: imsic,
        ).addMsiMaster(soc);
      },
      extraPorts: ['${spec.name}_msi_error_count'],
    );
  }
}

/// Registers the AIA devices through [register].
void registerAiaDevices(void Function(HarborDevice) register) {
  register(HarborImsicDevice());
  register(HarborAplicDevice());
}
