import 'dart:async';

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  for (final sampled in [false, true]) {
    for (final (sel, n) in [
      (1, 127),
      (0, 127),
      (1, 1),
      (0, 7),
      (1, 0),
      (0, 0),
    ]) {
      final kind = sel == 1 ? 'a DR' : 'an IR';
      final clockKind = sampled ? 'a clock enable' : 'a gate clock';
      test(
        '$kind frame with a scan of $n walks the inner TAP on $clockKind',
        () async {
          final tunnel = JtagBscanTunnel(sampledInner: sampled);
          final clk = SimpleClockGenerator(10).clk;
          tunnel.input('clk').srcConnection! <= clk;
          Logic src(String name) => tunnel.input(name).srcConnection!;
          for (final name in [
            'reset',
            'jtck',
            'jtdi',
            'jupdate',
            'inner_tdo',
          ]) {
            src(name).inject(0);
          }
          for (final name in ['jshift', 'jce1', 'jrstn']) {
            src(name).inject(1);
          }
          await tunnel.build();
          if (sampled) {
            src('jtms').inject(0);
          }

          // Frame bits: sel, 7 width bits LSB first, the payload (N + 1 bits for
          // a DR scan and N for an IR scan) and 3 idle bits.
          final bits = [
            sel,
            for (var i = 0; i < 7; i++) (n >> i) & 1,
            for (var i = 0; i < (sel == 1 ? n + 1 : n); i++) i & 1,
            0,
            0,
            0,
          ];

          final tmsHigh = <int>[];
          var tckCount = 0;
          tunnel.output(sampled ? 'inner_tck_en' : 'inner_tck').posedge.listen((
            _,
          ) {
            if (tunnel.output('inner_tms').value.toBool()) {
              tmsHigh.add(tckCount);
            }
            tckCount++;
          });

          Simulator.setMaxSimTime(100000);
          src('reset').inject(1);
          if (sampled) {
            src('por').inject(1);
          } else {
            src('jrstn').inject(0);
          }
          unawaited(Simulator.run());
          for (var i = 0; i < 4; i++) {
            await clk.nextPosedge;
          }
          src('reset').inject(0);
          if (sampled) {
            src('por').inject(0);
          } else {
            src('jrstn').inject(1);
          }
          await clk.nextPosedge;
          Future<void> tck(int tms) async {
            if (sampled) {
              src('jtms').inject(tms);
            }
            src('jtck').inject(0);
            for (var i = 0; i < 4; i++) {
              await clk.nextPosedge;
            }
            src('jtck').inject(1);
            for (var i = 0; i < 4; i++) {
              await clk.nextPosedge;
            }
          }

          // The mirror of the outer TAP leaves reset in Test-Logic-Reset and
          // walks to Shift-DR.
          if (sampled) {
            for (final tms in [0, 1, 0, 0]) {
              await tck(tms);
            }
          }
          for (final b in bits) {
            src('jtdi').inject(b);
            await tck(0);
          }
          await Simulator.endSimulation();

          expect(tckCount, bits.length);
          expect(tmsHigh, [if (sel == 0) 4, 5, if (n > 0) 8 + n - 1, 8 + n]);
        },
      );
    }
  }
}
