import 'package:harbor/harbor.dart';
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

void main() {
  final set = HarborDeviceSet.standard();

  List<String> issues(List<String> texts, {HarborBoard? board}) {
    final found = <HarborDeviceIssue>[];
    final specs = set.parseAll(texts, _ctx(const [], board), found);
    return [
      for (final i in [...found, ...set.check(specs, _ctx(specs, board))])
        i.toString(),
    ];
  }

  const uarts = ['uart1=uart:0x10000000', 'uart2=uart:0x10001000'];

  test('the standard set has the pinmux device', () {
    expect(set.devices.map((d) => d.type), contains('pinmux'));
  });

  test('a good pinmux has no issues', () {
    expect(
      issues([...uarts, 'pinmux:0x4000:banks=2,mux=0@uart1.tx+1@uart1.rx']),
      isEmpty,
    );
    expect(
      issues([
        ...uarts,
        'pinmux:0x4000:banks=1+2,mux=b0.0@uart1.tx+b0.0@uart2.tx+'
            'b1.0@uart1.rx+b1.1@uart2.rx',
      ]),
      isEmpty,
    );
  });

  test('pinmux check issues', () {
    String one(String text) {
      final found = issues([...uarts, text]);
      expect(found, hasLength(1), reason: text);
      return found.single;
    }

    expect(one('pinmux:0x4000:mux=0@uart1.tx'), contains('needs banks'));
    expect(one('pinmux:0x4000:banks=2'), contains('needs a mux'));
    expect(
      one('pinmux:0x4000:banks=3,mux=0@uart1.tx+2@uart1.rx'),
      contains('pad 1 of bank 0 has no function'),
    );
    expect(one('pinmux:0x4000:banks=2,mux=0@nosuch.tx'), contains('nosuch'));
    expect(
      one('pinmux:0x4000:banks=2,mux=0-1@uart1.tx'),
      contains('the range has 2 pads'),
    );
    expect(
      one('pinmux:0x4000:banks=2+2,mux=0@uart1.tx'),
      contains('needs a bank prefix'),
    );
  });

  test('a board pad of a muxed input is an issue', () {
    final board = HarborBoard(
      name: 'test-board',
      vendor: HarborFpgaVendor.openXc7,
      device: 'xc7s50',
      package: 'csga324',
      oscillatorHz: 100000000,
      pins: const {'uart1_tx': 'A1 LVCMOS33', 'uart1_rx': 'A2 LVCMOS33'},
    );
    expect(
      issues([...uarts, 'pinmux:0x4000:banks=1,mux=0@uart1.tx'], board: board),
      isEmpty,
    );
    expect(
      issues([
        ...uarts,
        'pinmux:0x4000:banks=1,mux=0@uart1.rx',
      ], board: board).single,
      contains('the board binds the pad uart1_rx'),
    );
  });

  test('apply joins two pinmux devices in one SoC', () {
    final texts = [
      ...uarts,
      'pa=pinmux:0x4000:banks=2,mux=0@uart1.tx+1@uart1.rx',
      'pb=pinmux:0x5000:banks=2,mux=0@uart2.tx+1@uart2.rx+0@uart1.tx',
    ];
    final found = <HarborDeviceIssue>[];
    final specs = set.parseAll(texts, _ctx(), found);
    expect(found, isEmpty);
    final soc = HarborSoC(name: 't', compatible: 't');
    set.apply(soc, specs, _ctx(specs));
    final pms = soc.peripherals.whereType<HarborPinmux>().toList();
    expect(pms.map((p) => p.name), ['pa', 'pb']);
    final uartsBuilt = soc.peripherals.whereType<HarborUart>().toList();
    for (final (i, pm) in pms.indexed) {
      final u = uartsBuilt[i];
      final tx = pm.pinSignals.indexWhere((s) => s.name == 'uart${i + 1}.tx');
      final rx = pm.pinSignals.indexWhere((s) => s.name == 'uart${i + 1}.rx');
      expect(pm.input('fn_out_$tx').srcConnection!.srcConnection, u.tx);
      expect(
        u.input('rx').srcConnection!.srcConnection,
        pm.output('fn_in_$rx'),
      );
      expect(soc.exposedPinsOf(u), {'tx': 'uart${i + 1}_tx'});
      expect(soc.exposedPinsOf(pm), {
        'pad_in': '${pm.name}_pad_in',
        'pad_out': '${pm.name}_pad_out',
        'pad_oe': '${pm.name}_pad_oe',
      });
    }
    final shared = pms[1].pinSignals.indexWhere((s) => s.name == 'uart1.tx');
    expect(
      pms[1].input('fn_out_$shared').srcConnection!.srcConnection,
      uartsBuilt[0].tx,
    );
  });

  test('an input in two pinmux devices is an issue', () {
    expect(
      issues([
        ...uarts,
        'pa=pinmux:0x4000:banks=1,mux=0@uart1.rx',
        'pb=pinmux:0x5000:banks=1,mux=0@uart1.rx',
      ]).single,
      contains("input 'uart1.rx' is also in the mux of pa"),
    );
  });

  test('the spec size sets the pinmux window', () {
    final found = <HarborDeviceIssue>[];
    final specs = set.parseAll(
      [...uarts, 'pinmux:0x4000:0x100:banks=1,mux=0@uart1.tx'],
      _ctx(),
      found,
    );
    expect(found, isEmpty);
    final soc = HarborSoC(name: 't', compatible: 't');
    set.apply(soc, specs, _ctx(specs));
    final pm = soc.peripherals.whereType<HarborPinmux>().single;
    expect(pm.size, 0x100);
    expect(pm.dtNode.reg.size, 0x100);
    expect(
      issues([...uarts, 'pinmux:0x4000:0x180:banks=1,mux=0@uart1.tx']).single,
      contains('is not a power of two'),
    );
  });
}
