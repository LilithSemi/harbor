import 'package:harbor/harbor.dart';
import 'package:test/test.dart';

class _Probe extends HarborDevice {
  @override
  String get type => 'probe';
  @override
  int? get defaultSize => 0x1000;
  @override
  List<HarborDeviceParam> get params => const [
    HarborDeviceParam.flag('dma', doc: 'Use DMA.'),
    HarborDeviceParam.integer(
      'depth',
      doc: 'Queue depth.',
      defaultValue: 2,
      min: 1,
      max: 8,
    ),
    HarborDeviceParam.enumeration(
      'mode',
      doc: 'Mode.',
      allowed: ['a', 'b'],
      defaultValue: 'a',
    ),
    HarborDeviceParam.clock('clock', doc: 'Clock domain.'),
  ];
  @override
  HarborDeviceParts build(HarborDeviceSpec s, HarborDeviceContext c) =>
      const HarborDeviceParts();
}

void main() {
  final set = HarborDeviceSet()..register(_Probe());
  final ctx = HarborDeviceContext.fromValues(fabricHz: 50000000);

  (HarborDeviceSpec?, List<String>) parse(String t) {
    final (s, issues) = set.parse(t, ctx);
    return (s, [for (final i in issues) i.toString()]);
  }

  test('defaults fill every param', () {
    final (s, issues) = parse('probe:0x1000');
    expect(issues, isEmpty);
    expect(s!.name, 'probe0');
    expect(s.address, 0x1000);
    expect(s.size, 0x1000);
    expect(s.get<bool>('dma'), false);
    expect(s.get<int>('depth'), 2);
    expect(s.get<String>('mode'), 'a');
    expect(s.clock, isNull);
  });

  test('name, size and params', () {
    final (s, issues) = parse(
      'p1=probe:0x1000:4K:dma=true,depth=4,mode=b,clock=periph',
    );
    expect(issues, isEmpty);
    expect(s!.name, 'p1');
    expect(s.size, 4096);
    expect(s.get<bool>('dma'), true);
    expect(s.get<int>('depth'), 4);
    expect(s.get<String>('mode'), 'b');
    expect(s.clock, 'periph');
  });

  test('params without a size token', () {
    final (s, issues) = parse('probe:0x1000:dma=1');
    expect(issues, isEmpty);
    expect(s!.get<bool>('dma'), true);
    expect(s.size, 0x1000);
  });

  test('size suffix M', () {
    expect(parse('probe:0x1000:16M').$1!.size, 16777216);
  });

  test('missing address', () {
    expect(parse('probe').$2, ['probe0: needs an address']);
  });

  test('unexpected token', () {
    expect(
      parse('probe:0x1000:foo').$2.single,
      contains("unexpected token 'foo'"),
    );
  });

  test('integer above max', () {
    final (_, issues) = parse('probe:0x1000:depth=9');
    expect(issues.single, contains('depth'));
    expect(issues.single, contains('9 is above 8'));
  });

  test('enumeration lists allowed values', () {
    expect(parse('probe:0x1000:mode=c').$2.single, contains('a, b'));
  });

  test('unknown key lists known keys', () {
    expect(
      parse('probe:0x1000:speed=1').$2.single,
      contains('clock, depth, dma, mode'),
    );
  });

  test('duplicate key', () {
    expect(
      parse('probe:0x1000:dma=true,dma=false').$2.single,
      contains('duplicate'),
    );
  });

  test('bad address has key address', () {
    final (_, issues) = set.parse('probe:0xZZ', ctx);
    expect(issues.single.key, 'address');
  });

  test('unknown type lists known types', () {
    expect(parse('nosuch:0x0').$2.single, contains('probe'));
  });

  test('bad name', () {
    expect(parse('Bad=probe:0x0').$2.single, contains('name'));
  });
}
