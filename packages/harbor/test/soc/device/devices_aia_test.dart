import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

HarborDeviceContext _ctx({
  HarborFabricKind fabric = HarborFabricKind.wishbone,
  int harts = 1,
  int? addressWidth = 32,
  Iterable<HarborDeviceSpec> devices = const [],
}) => HarborDeviceContext.fromValues(
  fabricHz: 50000000,
  fabric: fabric,
  busAddressWidth: addressWidth,
  busDataWidth: 32,
  hartCount: harts,
  devices: devices,
);

const _imsic = 'imsic=imsic:0x28000000:mbase=0x24000000';
const _aplic = 'aplic=aplic:0x0c000000';

void main() {
  final set = HarborDeviceSet.standard();

  List<HarborDeviceSpec> specs(
    List<String> texts, {
    HarborDeviceContext? ctx,
    List<HarborDeviceIssue>? issues,
  }) {
    final found = issues ?? <HarborDeviceIssue>[];
    final s = set.parseAll(texts, ctx ?? _ctx(), found);
    if (issues == null) expect(found, isEmpty);
    return s;
  }

  List<String> checked(List<String> texts, {int harts = 1}) => [
    for (final i in set.check(
      specs(texts, ctx: _ctx(harts: harts)),
      _ctx(harts: harts),
    ))
      '$i',
  ];

  test('the standard set has the aia devices', () {
    expect(set.devices.map((d) => d.type), containsAll(['imsic', 'aplic']));
  });

  group('defaults', () {
    test('the imsic size is the supervisor window', () {
      expect(specs([_imsic]).single.size, 0x1000);
      expect(specs([_imsic], ctx: _ctx(harts: 2)).single.size, 0x2000);
      final guest = specs(['$_imsic,guest-bits=2']).single;
      expect(guest.size, 0x4000);
      expect(guest.get<int>('ids'), 63);
      expect(guest.get<bool>('machine'), isTrue);
      expect(guest.get<String>('ports'), 'top');
    });

    test('the aplic size follows the mode and the domains', () {
      expect(specs([_aplic]).single.size, 0x8000);
      expect(specs(['$_aplic:supervisor=false']).single.size, 0x4000);
      expect(specs(['$_aplic:mode=direct']).single.size, 0x10000);
      final s = specs([_aplic]).single;
      expect(s.get<String>('mode'), 'msi');
      expect(s.get<bool>('delegate'), isTrue);
    });

    test('the aplic sources count the device interrupt lines', () {
      final s = specs(['uart:0x10000000', 'gpio:0x10001000', _aplic]);
      expect(s.last.get<int>('sources'), 3);
      expect(specs([_aplic]).single.get<int>('sources'), 2);
      // A standalone parse sees no devices.
      expect(set.parse(_aplic, _ctx()).$1!.get<int>('sources'), 31);
      expect(
        specs(['clint:0x2000000', _aplic]).last.get<int>('sources'),
        2,
        reason: 'one source past source 0 at least',
      );
    });
  });

  group('check', () {
    test('a clint, an imsic and an aplic have no issue', () {
      expect(checked(['clint:0x2000000', _imsic, _aplic]), isEmpty);
      expect(checked([_imsic, _aplic], harts: 4), isEmpty);
    });

    test('an aplic in msi mode needs an imsic with machine files', () {
      expect(checked([_aplic]), [
        'aplic: mode: msi mode needs an imsic device',
      ]);
      expect(checked(['imsic=imsic:0x28000000:machine=false', _aplic]), [
        'aplic: mode: msi mode needs the machine files of imsic',
      ]);
      expect(checked(['$_aplic:mode=direct']), isEmpty);
    });

    test('a second imsic and a second aplic give issues', () {
      expect(
        checked([
          _imsic,
          'b=imsic:0x30000000:mbase=0x34000000',
          _aplic,
          'c=aplic:0x0c100000',
        ]),
        [
          'b: a SoC takes one imsic, imsic is first',
          'c: a SoC takes one aplic, aplic is first',
        ],
      );
    });

    test('an aplic and a plic do not go in one set', () {
      expect(checked([_imsic, _aplic, 'plic:0x40000000']), [
        'aplic: a SoC takes a plic or an aplic, plic0 is also in the set',
      ]);
    });

    test('sources out of range', () {
      final issues = <HarborDeviceIssue>[];
      specs(['$_aplic:sources=1', '$_aplic:sources=1025'], issues: issues);
      expect(issues.map((i) => '$i'), [
        'aplic: sources: 1 is below 2',
        'aplic: sources: 1025 is above 1024',
      ]);
      expect(
        checked([
          'uart:0x10000000',
          'uart:0x10001000',
          _imsic,
          '$_aplic:sources=2',
        ]),
        ['aplic: sources: the devices need 3 sources with source 0'],
      );
    });

    test('imsic params', () {
      final issues = <HarborDeviceIssue>[];
      specs(['$_imsic,ids=64', '$_imsic,xlen=48'], issues: issues);
      expect(issues.map((i) => '$i'), [
        'imsic: ids: 64 is not one less than a multiple of 64',
        'imsic: xlen: 48 is not 32 or 64',
      ]);
      expect(checked(['imsic=imsic:0x28000000']), [
        'imsic: mbase: is necessary with machine files',
      ]);
      expect(checked(['imsic=imsic:0x28000000:machine=false,mbase=0x0']), [
        'imsic: mbase: must not be given without machine files',
      ]);
      expect(checked(['$_imsic,ports=internal']), [
        'imsic: ports: internal ports need same-clock, the device has no '
            'core clock',
      ]);
      expect(checked(['imsic=imsic:0x28000800:mbase=0x24000000']), [
        'imsic: address: must be aligned to 0x1000',
      ]);
      expect(checked(['imsic=imsic:0x28000000:mbase=0x28000000']), [
        'imsic: mbase: the machine files overlap the supervisor files',
      ]);
      expect(checked([_imsic, 'uart:0x24000000']), [
        'imsic: mbase: the machine files overlap uart0',
      ]);
      expect(checked(['imsic=imsic:0x28000000:0x2000:mbase=0x24000000']), [
        'imsic: size: the supervisor files take 0x1000 bytes',
      ]);
    });

    test('aplic address and size', () {
      expect(checked([_imsic, 'aplic=aplic:0x0c004000']), [
        'aplic: address: must be aligned to 0x8000',
      ]);
      expect(checked([_imsic, 'aplic=aplic:0x0c000000:0x4000']), [
        'aplic: size: the domains take 0x8000 bytes',
      ]);
    });

    test('the fabric address width', () {
      List<String> issues(int? width) {
        final ctx = _ctx(addressWidth: width);
        return [
          for (final i in set.check(specs([_imsic, _aplic], ctx: ctx), ctx))
            '$i',
        ];
      }

      expect(issues(null), [
        'imsic: needs the fabric address width in the context',
      ]);
      expect(issues(64), [
        'aplic: msi mode needs a fabric address width of 13 to 56 bits',
      ]);
      expect(issues(56), isEmpty);
    });
  });

  group('build', () {
    tearDown(() async => Simulator.reset());

    for (final kind in [HarborFabricKind.wishbone, HarborFabricKind.axi4]) {
      test('apply gives the SoC aia routing (${kind.name})', () {
        final ctx = _ctx(fabric: kind);
        final s = specs([
          '$_imsic,ports=internal,same-clock=true',
          'uart:0x10000000',
          _aplic,
        ], ctx: ctx);
        final soc = HarborSoC(name: 't', compatible: 't', fabricKind: kind);
        set.apply(soc, s, ctx);
        for (final h in soc.imsicHarts) {
          h.tieOff();
        }
        expect(soc.imsicHarts, hasLength(1));
        final routing = HarborInterruptRouting.forSoC(soc)!;
        expect(routing.imsic!.name, 'imsic');
        expect(routing.aplic!.delivery, HarborAplicDelivery.msi);
        expect(routing.aplic!.sources, 2);
        expect(soc.masters, contains(routing.aplic));
        expect(soc.outputs, contains('aplic_msi_error_count'));
        expect(soc.outputs, contains('imsic_ignored_msi_count'));
      });
    }

    test('direct mode builds standalone', () {
      final s = specs(['$_aplic:mode=direct,delegate=false']).single;
      final parts = set.devices
          .firstWhere((d) => d.type == 'aplic')
          .build(s, _ctx(harts: 2));
      final aplic = parts.peripheral! as HarborAplic;
      expect(aplic.delivery, HarborAplicDelivery.direct);
      expect(aplic.harts, 2);
      expect(aplic.direct!.resetDelegated, isFalse);
      expect(aplic.busRange, const BusAddressRange(0x0C000000, 0x10000));
    });

    test('top ports clash with a SoC port', () {
      final ctx = _ctx();
      final s = specs([_imsic], ctx: ctx);
      final soc = HarborSoC(name: 't', compatible: 't');
      soc.createPort('csr0_seip', PortDirection.output);
      expect(
        () => set.apply(soc, s, ctx),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('the pad csr0_seip is also on a port of the SoC'),
          ),
        ),
      );
    });
  });
}
