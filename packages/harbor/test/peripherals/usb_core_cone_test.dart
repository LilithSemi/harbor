/// The endpoint 0 IN put of [HarborUsbCore] starts at flops, and the flops
/// that replace the byte count compares hold the same values.
library;

import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';
import 'package:test/test.dart';

import 'usb_core_harness.dart';

/// The flops, submodule outputs and inputs of [core] that drive [signal]
/// through gates only.
Set<String> _cone(Module core, Logic signal) {
  final seen = <Logic>{};
  final out = <String>{};
  final stack = [signal];
  while (stack.isNotEmpty) {
    final l = stack.removeLast();
    if (!seen.add(l)) continue;
    final m = l.parentModule;
    if (m == core && l.isInput) {
      out.add(l.name);
      continue;
    }
    final src = l.srcConnection;
    if (src != null) {
      final sm = src.parentModule;
      if (src.isOutput && (sm is Sequential || sm is FlipFlop)) {
        out.add(l.name);
        continue;
      }
      if (src.isOutput && sm is BridgeModule) {
        out.add('${sm.name}.${src.name}');
        continue;
      }
      stack.add(src);
    }
    if (m != null && m != core && l.isOutput) {
      stack.addAll(m.inputs.values);
    }
  }
  return out;
}

void main() {
  tearDown(() async {
    await Simulator.reset();
  });

  test('the endpoint 0 put and request start at flops', () async {
    final (dut, _, _, _, _) = await buildCoreHarness();
    final core = dut.subModules.firstWhere((m) => m.name == 'core');
    final pe = core.subModules.firstWhere((m) => m.name == 'fs_pe');
    for (final port in ['in_ep_data_put', 'in_ep_req']) {
      final cone = _cone(core, pe.input(port));
      expect(cone, contains('ep0_put_q'), reason: port);
      for (final late in [
        'bytes_sent',
        'ctrl_state',
        'setup_byte_6',
        'setup_byte_7',
        'desc_rom.length',
      ]) {
        expect(cone, isNot(contains(late)), reason: '$port from $late');
      }
    }
    await Simulator.endSimulation();
  });

  test('the flops hold the byte count compares on each clock', () async {
    final (dut, host, clk, _, _) = await buildCoreHarness(inResponseLength: 64);
    final core = dut.subModules.firstWhere((m) => m.name == 'core');
    final rom = core.subModules.firstWhere((m) => m.name == 'desc_rom');
    Logic sig(String name) => core.signals.firstWhere((s) => s.name == name);
    final all = sig('all_data_sent_q');
    final put = sig('ep0_put_q');
    final state = sig('ctrl_state');
    final sent = sig('bytes_sent');
    final wLength = sig('w_length');
    final standard = sig('is_standard_q');
    final last = sig('func_last_latched_q');
    final status = [sig('is_get_status_q'), sig('is_get_status_ep_q')];
    final one = [sig('is_get_config_q'), sig('is_get_interface_q')];
    final romLength = rom.output('length');

    final errors = <String>[];
    var cycles = 0;
    var putHigh = 0;
    final sub = clk.negedge.listen((_) {
      cycles++;
      final bs = sent.value.toInt();
      final wl = wLength.value.toInt();
      final int len;
      if (status.any((s) => s.value.toBool())) {
        len = 2;
      } else if (one.any((s) => s.value.toBool())) {
        len = 1;
      } else {
        len = romLength.value.toInt();
      }
      final trunc = bs >= wl;
      final want = standard.value.toBool()
          ? bs >= len || trunc
          : last.value.toBool() || trunc;
      final wantPut = state.value.toInt() == 2 && !want;
      if (all.value.toBool() != want || put.value.toBool() != wantPut) {
        if (errors.length < 4) {
          errors.add(
            'cycle $cycles: all ${all.value} want $want, put ${put.value} '
            'want $wantPut, sent $bs, wLength $wl',
          );
        }
      }
      if (put.value.toBool()) putHigh++;
    });

    final dev = await host.controlRead(0, [0x80, 6, 0, 1, 0, 0, 0x40, 0]);
    expect(dev, devDesc);
    final cfg = await host.controlRead(0, [0x80, 6, 0, 2, 0, 0, 9, 0]);
    expect(cfg, cfgDescHeader);
    final str = await host.controlRead(0, [0x80, 6, 9, 3, 0, 0, 0xFF, 0]);
    expect(str, boundaryDesc64);
    final st = await host.controlRead(0, [0x80, 0, 0, 0, 0, 0, 2, 0]);
    expect(st, [0, 0]);
    final fnIn = await host.controlRead(0, [0xA1, 2, 0, 0, 0, 0, 0xFF, 0]);
    expect(fnIn, List.generate(64, (i) => i + 1));
    final fnShort = await host.controlRead(0, [0xA1, 2, 0, 0, 0, 0, 10, 0]);
    expect(fnShort, List.generate(10, (i) => i + 1));
    final ok = await host.controlWrite(
      0,
      [0x21, 1, 0, 0, 0, 0, 3, 0],
      [7, 8, 9],
    );
    expect(ok, isTrue);

    await sub.cancel();
    await Simulator.endSimulation();
    expect(errors, isEmpty);
    expect(putHigh, greaterThan(100));
  });
}
