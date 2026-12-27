import 'package:harbor_formal/harbor_formal.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

import 'bench.dart';

// An interface with the given ports, all driven from the bench inputs.
class _Ports extends Interface<PairDirection> {
  final Map<String, int> widths;

  _Ports(this.widths) {
    setPorts(
      [
        for (final MapEntry(:key, :value) in widths.entries)
          Logic.port(key, value),
      ],
      [PairDirection.fromProvider],
    );
  }

  @override
  _Ports clone() => _Ports(widths);
}

Bench _bench(
  Map<String, int> widths,
  FormalChecker Function(Logic clk, Logic reset, Interface<PairDirection> intf)
  make,
) => Bench(widths, (clk, reset, ins) {
  final intf = _Ports(widths);
  for (final n in widths.keys) {
    intf.port(n) <= ins[n]!;
  }
  return make(clk, reset, intf);
});

const _axiWidths = {
  'AWID': 2,
  'AWADDR': 16,
  'AWLEN': 8,
  'AWSIZE': 3,
  'AWBURST': 2,
  'AWLOCK': 1,
  'AWCACHE': 4,
  'AWPROT': 3,
  'AWQOS': 4,
  'AWVALID': 1,
  'AWREADY': 1,
  'WDATA': 32,
  'WSTRB': 4,
  'WLAST': 1,
  'WVALID': 1,
  'WREADY': 1,
  'BID': 2,
  'BRESP': 2,
  'BVALID': 1,
  'BREADY': 1,
  'ARID': 2,
  'ARADDR': 16,
  'ARLEN': 8,
  'ARSIZE': 3,
  'ARBURST': 2,
  'ARLOCK': 1,
  'ARCACHE': 4,
  'ARPROT': 3,
  'ARQOS': 4,
  'ARVALID': 1,
  'ARREADY': 1,
  'RID': 2,
  'RDATA': 32,
  'RRESP': 2,
  'RLAST': 1,
  'RVALID': 1,
  'RREADY': 1,
};

const _wbWidths = {
  'CYC': 1,
  'STB': 1,
  'WE': 1,
  'ADR': 16,
  'DAT_MOSI': 32,
  'SEL': 4,
  'ACK': 1,
  'DAT_MISO': 32,
  'ERR': 1,
};

void main() {
  tearDown(Simulator.reset);

  group('HandshakeChecker', () {
    Bench bench() => Bench({'v': 1, 'r': 1, 'd': 8}, (clk, reset, ins) {
      return HandshakeChecker(
        clk,
        reset,
        valid: ins['v']!,
        ready: ins['r']!,
        payload: [ins['d']!],
        prefix: 'ch_',
      );
    });
    // valid at cycle 3, ready at cycle 5, a second beat at 6 and 7.
    List<Map<String, int>> good() => [
      for (var i = 0; i < 10; i++)
        {
          'v': i >= 3 && i <= 7 ? 1 : 0,
          'r': i >= 5 ? 1 : 0,
          'd': i < 6 ? 0x11 : 0x22 + i,
        },
    ];

    test('a good stream passes', () async {
      await runSteps(bench(), good());
    });

    test('valid that drops before ready throws', () async {
      final steps = good()..[4] = {...good()[4], 'v': 0};
      expect(runSteps(bench(), steps), violation('ch_valid_held', 4));
    });

    test('a payload change before ready throws', () async {
      final steps = good()..[5] = {...good()[5], 'd': 0x99};
      expect(runSteps(bench(), steps), violation('ch_payload_stable', 5));
    });

    test('a valid held through reset is not a violation', () async {
      final steps = [
        for (var i = 0; i < 6; i++) {'v': i < 2 ? 1 : 0, 'r': 0, 'd': 1},
      ];
      await runSteps(bench(), steps);
    });

    test('a trace with no reset never throws', () async {
      final steps = [
        for (var i = 0; i < 6; i++) {'v': i.isEven ? 1 : 0, 'r': 0, 'd': i},
      ];
      await runSteps(bench(), steps, resetCycles: 0);
    });

    test('a drop after the first edge out of reset throws', () async {
      final steps = [
        for (var i = 0; i < 6; i++) {'v': i == 2 ? 1 : 0, 'r': 0, 'd': 1},
      ];
      expect(runSteps(bench(), steps), violation('ch_valid_held', 3));
    });
  });

  group('Axi4Checker', () {
    Bench bench() => _bench(_axiWidths, (clk, reset, intf) {
      return Axi4Checker(clk, reset, intf);
    });
    final idle = {
      for (final n in [
        'AWVALID',
        'WVALID',
        'BVALID',
        'ARVALID',
        'RVALID',
        'AWLEN',
        'ARLEN',
        'WLAST',
        'RLAST',
        'AWID',
        'ARID',
        'RID',
        'BID',
        'AWADDR',
        'ARADDR',
        'AWSIZE',
        'ARSIZE',
        'AWBURST',
        'ARBURST',
        'AWLOCK',
        'ARLOCK',
        'AWCACHE',
        'ARCACHE',
        'AWPROT',
        'ARPROT',
        'AWQOS',
        'ARQOS',
        'WDATA',
        'WSTRB',
        'RDATA',
        'RRESP',
        'BRESP',
      ])
        n: 0,
      'AWREADY': 1,
      'WREADY': 1,
      'BREADY': 1,
      'ARREADY': 1,
      'RREADY': 1,
    };
    // A write of 2 beats on ID 1 and a read of 3 beats on ID 2, with the
    // W data of the write before its AW.
    Map<int, Map<String, int>> burst({int wLastAt = 4, int rLastAt = 9}) => {
      3: {'WVALID': 1, 'WDATA': 1, 'WLAST': wLastAt == 3 ? 1 : 0},
      4: {'WVALID': 1, 'WDATA': 2, 'WLAST': wLastAt == 4 ? 1 : 0},
      5: {'AWVALID': 1, 'AWID': 1, 'AWLEN': 1, 'AWADDR': 0x40},
      6: {'BVALID': 1, 'BID': 1, 'ARVALID': 1, 'ARID': 2, 'ARLEN': 2},
      7: {'RVALID': 1, 'RID': 2, 'RLAST': rLastAt == 7 ? 1 : 0},
      8: {'RVALID': 1, 'RID': 2, 'RLAST': rLastAt == 8 ? 1 : 0},
      9: {'RVALID': 1, 'RID': 2, 'RLAST': rLastAt == 9 ? 1 : 0},
    };

    test('a good stream passes', () async {
      await runSteps(bench(), stream(14, idle, burst()));
    });

    test('AWVALID that drops before AWREADY throws', () async {
      expect(
        runSteps(
          bench(),
          stream(10, idle, {
            3: {'AWVALID': 1, 'AWREADY': 0},
          }),
        ),
        violation('aw_valid_held', 4),
      );
    });

    test('an AR payload change before ARREADY throws', () async {
      expect(
        runSteps(
          bench(),
          stream(10, idle, {
            3: {'ARVALID': 1, 'ARREADY': 0, 'ARADDR': 4},
            4: {'ARVALID': 1, 'ARADDR': 8},
          }),
        ),
        violation('ar_payload_stable', 4),
      );
    });

    test('an early WLAST before its AW throws when the AW comes', () async {
      expect(
        runSteps(bench(), stream(14, idle, burst(wLastAt: 3))),
        violation('w_len', 6),
      );
    });

    test('an early RLAST throws', () async {
      expect(
        runSteps(bench(), stream(14, idle, burst(rLastAt: 8))),
        violation('r_last', 8),
      );
    });

    test('an R beat with no read throws', () async {
      expect(
        runSteps(
          bench(),
          stream(10, idle, {
            4: {'RVALID': 1, 'RID': 3, 'RLAST': 1},
          }),
        ),
        violation('r_unexpected', 4),
      );
    });

    Future<void> run(Map<int, Map<String, int>> at, {int depth = 16}) =>
        runSteps(
          _bench(
            _axiWidths,
            (clk, reset, intf) => Axi4Checker(clk, reset, intf, depth: depth),
          ),
          stream(14, idle, at),
        );

    test('a late WLAST throws at beat AWLEN', () async {
      expect(
        run({
          3: {'AWVALID': 1, 'AWLEN': 1},
          4: {'WVALID': 1},
          5: {'WVALID': 1},
          6: {'WVALID': 1, 'WLAST': 1},
        }),
        violation('w_last', 5),
      );
    });

    test('a missing WLAST throws at its beat', () async {
      expect(
        run({
          3: {'AWVALID': 1},
          4: {'WVALID': 1},
        }),
        violation('w_last', 4),
      );
    });

    test('an early WLAST after its AW throws at its beat', () async {
      expect(
        run({
          3: {'AWVALID': 1, 'AWLEN': 2},
          4: {'WVALID': 1},
          5: {'WVALID': 1, 'WLAST': 1},
        }),
        violation('w_last', 5),
      );
    });

    test('a late RLAST throws at beat ARLEN', () async {
      expect(
        run({
          3: {'ARVALID': 1, 'ARLEN': 1},
          4: {'RVALID': 1},
          5: {'RVALID': 1},
          6: {'RVALID': 1, 'RLAST': 1},
        }),
        violation('r_last', 5),
      );
    });

    test('a missing RLAST throws at its beat', () async {
      expect(
        run({
          3: {'ARVALID': 1},
          4: {'RVALID': 1},
        }),
        violation('r_last', 4),
      );
    });

    test('a B with no write throws', () async {
      expect(
        run({
          3: {'AWVALID': 1},
          4: {'BVALID': 1},
          5: {'WVALID': 1, 'WLAST': 1},
        }),
        violation('b_unexpected', 4),
      );
    });

    test('a B after the AW and the last W passes', () async {
      await run({
        3: {'AWVALID': 1},
        4: {'WVALID': 1, 'WLAST': 1},
        5: {'BVALID': 1},
      });
    });

    test('reads of one ID close in order', () async {
      final ok = {
        3: {'ARVALID': 1, 'ARID': 1, 'ARLEN': 1},
        4: {'ARVALID': 1, 'ARID': 1},
        5: {'RVALID': 1, 'RID': 1},
        6: {'RVALID': 1, 'RID': 1, 'RLAST': 1},
        7: {'RVALID': 1, 'RID': 1, 'RLAST': 1},
      };
      await run(ok);
      await Simulator.reset();
      expect(
        run({
          ...ok,
          5: {'RVALID': 1, 'RID': 1, 'RLAST': 1},
        }),
        violation('r_last', 5),
      );
    });

    test('more bursts than depth is a capacity error', () async {
      expect(
        run({
          3: {'ARVALID': 1},
          4: {'ARVALID': 1},
          5: {'ARVALID': 1},
        }, depth: 2),
        throwsA(
          isA<FormalCapacityExceeded>().having(
            (e) => e.name,
            'name',
            'ar_track_full',
          ),
        ),
      );
    });

    test('a capacity limit is an assumption in SystemVerilog', () async {
      final b = bench();
      await b.build();
      expect(
        svOf(b),
        matches(
          RegExp(
            r'// ar_track_full\nalways @\(posedge clk\) if '
            r'\(!reset\) assume ',
          ),
        ),
      );
    });

    group('a wide ID', () {
      final wide = {
        ..._axiWidths,
        for (final n in ['AWID', 'BID', 'ARID', 'RID']) n: 6,
      };
      Future<void> wideRun(Map<int, Map<String, int>> at) => runSteps(
        _bench(wide, (clk, reset, intf) => Axi4Checker(clk, reset, intf)),
        stream(14, idle, at),
      );
      final reads = {
        3: {'ARVALID': 1, 'ARID': 40, 'ARLEN': 1},
        4: {'ARVALID': 1, 'ARID': 7},
        5: {'RVALID': 1, 'RID': 7, 'RLAST': 1},
        6: {'RVALID': 1, 'RID': 40},
        7: {'RVALID': 1, 'RID': 40, 'RLAST': 1},
      };

      test('interleaved IDs pass', () async {
        await wideRun(reads);
      });

      test('an R beat of another ID throws', () async {
        expect(
          wideRun({
            ...reads,
            6: {'RVALID': 1, 'RID': 41},
          }),
          violation('r_unexpected', 6),
        );
      });

      test('a late RLAST throws', () async {
        expect(
          wideRun({
            ...reads,
            7: {'RVALID': 1, 'RID': 40},
          }),
          violation('r_last', 7),
        );
      });
    });
    test('a read-only port gets only the AR and R rules', () async {
      final ro = {
        for (final MapEntry(:key, :value) in _axiWidths.entries)
          if (key.startsWith('AR') || key.startsWith('R')) key: value,
      };
      final b = _bench(ro, (clk, reset, intf) => Axi4Checker(clk, reset, intf));
      await b.build();
      final sv = svOf(b);
      expect(sv, contains('// ar_valid_held'));
      expect(sv, contains('// r_last'));
      expect(sv, isNot(contains('// aw_valid_held')));
      expect(sv, isNot(contains('// w_last')));
    });
  });

  group('WishboneChecker', () {
    Bench bench() => _bench(_wbWidths, (clk, reset, intf) {
      return WishboneChecker(clk, reset, intf, prefix: 'wb_');
    });
    const idle = {
      'CYC': 0,
      'STB': 0,
      'WE': 0,
      'ADR': 0,
      'DAT_MOSI': 0,
      'SEL': 0,
      'ACK': 0,
      'DAT_MISO': 0,
      'ERR': 0,
    };
    const req = {'CYC': 1, 'STB': 1, 'WE': 1, 'ADR': 0x10, 'DAT_MOSI': 5};
    Map<int, Map<String, int>> write() => {
      3: req,
      4: req,
      5: {...req, 'ACK': 1},
    };

    test('a good stream passes', () async {
      await runSteps(bench(), stream(10, idle, write()));
    });

    test('STB without CYC throws', () async {
      expect(
        runSteps(
          bench(),
          stream(8, idle, {
            4: {'STB': 1},
          }),
        ),
        violation('wb_stb_cyc', 4),
      );
    });

    test('ACK without STB throws', () async {
      expect(
        runSteps(
          bench(),
          stream(8, idle, {
            4: {'CYC': 1, 'ACK': 1},
          }),
        ),
        violation('wb_ack_cyc_stb', 4),
      );
    });

    test('ERR without CYC throws', () async {
      expect(
        runSteps(
          bench(),
          stream(8, idle, {
            4: {'ERR': 1},
          }),
        ),
        violation('wb_err_cyc_stb', 4),
      );
    });

    test('STB that drops before ACK throws', () async {
      expect(
        runSteps(bench(), stream(10, idle, {3: req, 4: req, 5: idle})),
        violation('wb_stb_held', 5),
      );
    });

    test('an address change before ACK throws', () async {
      expect(
        runSteps(
          bench(),
          stream(10, idle, {
            ...write(),
            4: {...req, 'ADR': 0x14},
          }),
        ),
        violation('wb_request_stable', 4),
      );
    });

    test('a write data change before ACK throws', () async {
      expect(
        runSteps(
          bench(),
          stream(10, idle, {
            ...write(),
            4: {...req, 'DAT_MOSI': 6},
          }),
        ),
        violation('wb_data_stable', 4),
      );
    });

    test('read data may change while a read waits', () async {
      final rd = {...req, 'WE': 0};
      await runSteps(
        bench(),
        stream(10, idle, {
          3: rd,
          4: {...rd, 'DAT_MOSI': 9},
          5: {...rd, 'ACK': 1},
        }),
      );
    });
  });
}
