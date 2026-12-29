import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

HarborDeviceContext _ctx([
  Iterable<HarborDeviceSpec> devices = const [],
  HarborBoard? board,
]) => HarborDeviceContext.fromValues(
  board: board,
  fabricHz: 50000000,
  busAddressWidth: 32,
  busDataWidth: 32,
  devices: devices,
);

// A device with an 8-bit output bus with an output enable and a 2-bit input.
class _Bus extends HarborDevice {
  final bool fillInExtra;
  final int givenWidth;
  final bool dropSense;
  final bool dropOe;
  _Bus({
    this.fillInExtra = false,
    this.givenWidth = 8,
    this.dropSense = false,
    this.dropOe = false,
  });

  @override
  String get type => 'busdev';
  @override
  bool get needsAddress => false;
  @override
  List<HarborDeviceParam> get params => const [];
  @override
  List<HarborPinSource> pinSources(HarborDeviceSpec spec) => const [
    HarborPinSource.output('out', width: 8, hasOe: true),
    HarborPinSource.input('sense', width: 2, idle: 2),
  ];

  @override
  HarborDeviceParts build(HarborDeviceSpec spec, HarborDeviceContext ctx) {
    final nets = <String, ({Logic signal, Logic? oe})>{};
    void fill() {
      nets['out'] = (
        signal: Logic(name: '${spec.name}_out', width: givenWidth),
        oe: dropOe ? null : Logic(name: '${spec.name}_oe', width: givenWidth),
      );
      if (dropSense) return;
      nets['sense'] = (
        signal: Logic(name: '${spec.name}_sense', width: 2),
        oe: null,
      );
    }

    if (!fillInExtra) fill();
    return HarborDeviceParts(
      pinSources: nets,
      extra: fillInExtra ? (_) => fill() : null,
    );
  }
}

class _GpioSpy extends HarborGpioDevice {
  HarborDeviceParts? parts;

  @override
  HarborDeviceParts build(HarborDeviceSpec spec, HarborDeviceContext ctx) =>
      parts = super.build(spec, ctx);
}

void main() {
  HarborDeviceSet set() => HarborDeviceSet.standard()..register(_Bus());

  List<HarborDeviceIssue> issuesOf(HarborDeviceSet s, List<String> texts) {
    final issues = <HarborDeviceIssue>[];
    final specs = s.parseAll(texts, _ctx(), issues);
    return [...issues, ...s.check(specs, _ctx(specs))];
  }

  List<String> muxIssues(String gpio, {List<String> others = const []}) => [
    for (final i in issuesOf(set(), [
      'uart1=uart:0x10000000',
      'geyser=busdev',
      ...others,
      gpio,
    ]))
      i.toString(),
  ];

  test('parse gives the banks and mux text', () {
    final s = set();
    final specs = s.parseAll(
      ['gpio:0x3000:pins=32,banks=8+24,mux=b1.0@uart1.tx'],
      _ctx(),
      [],
    );
    expect(specs.single.get<String>('banks'), '8+24');
    expect(specs.single.get<String>('mux'), 'b1.0@uart1.tx');
    final bad = <HarborDeviceIssue>[];
    s.parseAll(['gpio:0x3000:banks=8+'], _ctx(), bad);
    expect(bad.single.key, 'banks');
  });

  test('a good mux has no issues', () {
    expect(
      muxIssues('gpio:0x3000:pins=32,mux=24-31@geyser.out+8@uart1.tx'),
      isEmpty,
    );
    expect(
      muxIssues(
        'gpio:0x3000:pins=32,banks=8+24,mux=b1.8@uart1.tx+b1.9@uart1.rx+'
        'b0.0-1@geyser.sense',
      ),
      isEmpty,
    );
    expect(muxIssues('gpio:0x3000:pins=32,mux=b0.8@uart1.tx'), isEmpty);
  });

  test('the mux check gives one issue for each bad entry', () {
    String one(String mux, {String banks = ''}) {
      final found = muxIssues('gpio:0x3000:pins=32$banks,mux=$mux');
      expect(found, hasLength(1), reason: mux);
      return found.single;
    }

    expect(one('8@nosuch.tx'), contains("no device named 'nosuch'"));
    expect(one('8@uart1.cts'), contains("'uart1' has no pin source 'cts'"));
    expect(one('8-9@uart1.tx'), contains('1 bits wide, the range has 2'));
    expect(one('24-30@geyser.out'), contains('8 bits wide'));
    expect(one('32@uart1.tx'), contains('outside the 32 pads'));
    expect(one('9-8@uart1.tx'), contains('reversed range'));
    expect(one('8-@uart1.tx'), contains('empty range'));
    expect(one('8@uart1.tx+8@uart1.tx'), contains('same source two times'));
    expect(one('8'), contains('is not [b<bank>.]'));
    expect(
      one('8@uart1.tx', banks: ',banks=8+24'),
      contains('needs a bank prefix'),
    );
    expect(
      one('b2.0@uart1.tx', banks: ',banks=8+24'),
      contains('names bank 2'),
    );
    expect(
      one('b0.8@uart1.tx', banks: ',banks=8+24'),
      contains('outside the 8 pads of bank 0'),
    );
  });

  test('two pads may take one source and one pad many sources', () {
    expect(
      muxIssues('gpio:0x3000:pins=32,mux=8@uart1.tx+9@uart1.tx+8@uart1.rx'),
      isEmpty,
    );
  });

  test('banks with more pads than pins is an issue', () {
    final found = muxIssues('gpio:0x3000:pins=16,banks=8+9,mux=b0.0@uart1.tx');
    expect(found.single, contains('the banks have 17 pads'));
  });

  test('an input in the mux of two gpios is an issue', () {
    final found = muxIssues(
      'gpio_b=gpio:0x4000:pins=8,mux=1@uart1.rx',
      others: ['gpio_a=gpio:0x3000:pins=8,mux=0@uart1.rx+2@uart1.tx'],
    );
    expect(found.single, contains("input 'uart1.rx' is also in the mux of"));
    expect(
      muxIssues(
        'gpio_b=gpio:0x4000:pins=8,mux=1@uart1.tx',
        others: ['gpio_a=gpio:0x3000:pins=8,mux=0@uart1.tx'],
      ),
      isEmpty,
    );
  });

  test('build gives the gpio its banks and links', () {
    final spy = _GpioSpy();
    final s = HarborDeviceSet()
      ..register(HarborUartDevice())
      ..register(_Bus())
      ..register(spy);
    final texts = [
      'uart1=uart:0x10000000',
      'geyser=busdev',
      'gpio:0x3000:pins=32,mux=24-31@geyser.out+8@uart1.tx+9@uart1.rx',
    ];
    final specs = s.parseAll(texts, _ctx(), []);
    s.apply(HarborSoC(name: 't', compatible: 't'), specs, _ctx(specs));
    final parts = spy.parts!;
    final gpio = parts.peripheral! as HarborGpio;
    expect(gpio.banks.single.padCount, 32);
    expect(gpio.pinSignals.map((f) => f.name), [
      for (var i = 0; i < 8; i++) 'geyser.out[$i]',
      'uart1.tx',
      'uart1.rx',
    ]);
    expect(gpio.pinSignals.last.idle, 1);
    expect(parts.pinmux.map((l) => (l.device, l.port, l.bit)), [
      for (var i = 0; i < 8; i++) ('geyser', 'out', i),
      ('uart1', 'tx', 0),
      ('uart1', 'rx', 0),
    ]);
    expect(parts.pinmux.first.hostOe, isNotNull);
    expect(parts.pinmux[8].hostOe, isNull);
  });

  test('apply joins each source after every extra', () {
    for (final inExtra in [false, true]) {
      final s = HarborDeviceSet.standard()
        ..register(_Bus(fillInExtra: inExtra));
      final texts = [
        'uart1=uart:0x10000000',
        'geyser=busdev',
        'gpio:0x3000:pins=32,mux=24-31@geyser.out+8@uart1.tx+9@uart1.rx+'
            '12-13@geyser.sense',
      ];
      final specs = s.parseAll(texts, _ctx(), []);
      final soc = HarborSoC(name: 't', compatible: 't');
      s.apply(soc, specs, _ctx(specs));
      final uart = soc.peripherals.whereType<HarborUart>().single;
      final gpio = soc.peripherals.whereType<HarborGpio>().single;
      expect(
        soc.exposedPinsOf(uart),
        {'tx': 'uart1_tx'},
        reason: 'a muxed output keeps its pad, a muxed input has none',
      );
      final tx = gpio.pinSignals.indexWhere((f) => f.name == 'uart1.tx');
      expect(gpio.input('fn_out_$tx').srcConnection!.srcConnection, uart.tx);
      final rx = gpio.pinSignals.indexWhere((f) => f.name == 'uart1.rx');
      expect(
        uart.input('rx').srcConnection!.srcConnection,
        gpio.output('fn_in_$rx'),
      );
      final o0 = gpio.pinSignals.indexWhere((f) => f.name == 'geyser.out[0]');
      expect(gpio.input('fn_oe_$o0').srcConnection!.srcConnection, isNotNull);
    }
  });

  test('a source of the wrong width at apply is a state error', () {
    final s = HarborDeviceSet.standard()..register(_Bus(givenWidth: 4));
    final specs = s.parseAll(['geyser=busdev'], _ctx(), []);
    expect(
      () => s.apply(HarborSoC(name: 't', compatible: 't'), specs, _ctx(specs)),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('is 4 bits, the declaration has 8'),
        ),
      ),
    );
  });

  test('a gpio with no mux is the same gpio as before', () {
    final s = set();
    final specs = s.parseAll(['gpio:0x3000:pins=16'], _ctx(), []);
    final parts = s.devices
        .firstWhere((d) => d.type == 'gpio')
        .build(specs.single, _ctx(specs));
    final gpio = parts.peripheral! as HarborGpio;
    expect(gpio.hasPinmux, isFalse);
    expect(gpio.definitionName, isNot(contains('mux')));
    expect(parts.pinmux, isEmpty);
  });

  test('a board pad of a muxed input is an issue, of an output it is not', () {
    final board = HarborBoard(
      name: 'test-board',
      vendor: HarborFpgaVendor.openXc7,
      device: 'xc7s50',
      package: 'csga324',
      oscillatorHz: 100000000,
      pins: const {'uart1_tx': 'A1 LVCMOS33', 'uart1_rx': 'A2 LVCMOS33'},
    );
    List<String> run(String mux) {
      final s = set();
      final specs = s.parseAll(
        ['uart1=uart:0x10000000', 'gpio:0x3000:pins=32,mux=$mux'],
        _ctx(const [], board),
        [],
      );
      return [for (final i in s.check(specs, _ctx(specs, board))) i.toString()];
    }

    expect(run('8@uart1.tx'), isEmpty);
    expect(
      run('9@uart1.rx').single,
      contains('the board binds the pad uart1_rx'),
    );
  });

  test('a board pad bound per bit of a muxed input is an issue', () {
    final board = HarborBoard(
      name: 'test-board',
      vendor: HarborFpgaVendor.openXc7,
      device: 'xc7s50',
      package: 'csga324',
      oscillatorHz: 100000000,
      pins: const {
        'geyser_sense[0]': 'A1 LVCMOS33',
        'geyser_sense[1]': 'A2 LVCMOS33',
      },
    );
    final s = set();
    final specs = s.parseAll(
      ['geyser=busdev', 'gpio:0x3000:pins=32,mux=12-13@geyser.sense'],
      _ctx(const [], board),
      [],
    );
    expect(
      [for (final i in s.check(specs, _ctx(specs, board))) i.toString()].single,
      contains('the board binds the pad geyser_sense[0]'),
    );
  });

  test('a window with no FUNC space is an issue', () {
    final found = muxIssues('gpio:0x3000:0x38:pins=32,mux=8@uart1.tx');
    expect(
      found.single,
      contains('needs 1 FUNC registers, the window has space for 0'),
    );
    expect(muxIssues('gpio:0x3000:0x40:pins=32,mux=8@uart1.tx'), isEmpty);
  });

  test('a declared source with no net at apply is a state error', () {
    final s = HarborDeviceSet.standard()..register(_Bus(dropSense: true));
    final specs = s.parseAll(['geyser=busdev'], _ctx(), []);
    expect(
      () => s.apply(HarborSoC(name: 't', compatible: 't'), specs, _ctx(specs)),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('pin source sense is not driven'),
        ),
      ),
    );
  });

  test('a missing output enable at apply is a state error', () {
    final s = HarborDeviceSet.standard()..register(_Bus(dropOe: true));
    final specs = s.parseAll(['geyser=busdev'], _ctx(), []);
    expect(
      () => s.apply(HarborSoC(name: 't', compatible: 't'), specs, _ctx(specs)),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('out has no output enable, the declaration has one'),
        ),
      ),
    );
  });

  test('the mux device name follows the instance name rule', () {
    for (final name in ['Uart1', '1uart', 'uart-1']) {
      expect(
        muxIssues('gpio:0x3000:pins=32,mux=8@$name.tx').single,
        contains('is not [b<bank>.]'),
        reason: name,
      );
    }
    expect(muxIssues('gpio:0x3000:pins=32,mux=8@uart1.tx'), isEmpty);
  });
}
