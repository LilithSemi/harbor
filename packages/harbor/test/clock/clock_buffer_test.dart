import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

HarborFpgaTarget _fpga(HarborFpgaVendor vendor) => HarborFpgaTarget(
  name: 'check',
  vendor: vendor,
  device: 'check',
  package: 'check',
);

class _Top extends Module {
  _Top(HarborDeviceTarget target, {required bool enable}) : super(name: 'top') {
    final clk = addInput('clk', Logic());
    final en = enable ? addInput('en', Logic()) : null;
    final buffer = HarborTargetClockBuffer(clk, target: target, enable: en);
    addOutput('clk_out') <= buffer.clockBufferOutput;
  }
}

Future<String> _sv(HarborDeviceTarget target, {required bool enable}) async {
  final top = _Top(target, enable: enable);
  await top.build();
  return SynthBuilder(top, SystemVerilogSynthesizer()).synthesisResults
      .expand((r) => r.toSynthFileContents())
      .map((f) => f.contents)
      .join('\n');
}

void main() {
  tearDown(Simulator.reset);

  group('emits the cell of the target', () {
    final cases = <(String, HarborDeviceTarget, bool, String)>[
      ('openXC7', _fpga(HarborFpgaVendor.openXc7), true, 'BUFGCE buffer'),
      ('openXC7', _fpga(HarborFpgaVendor.openXc7), false, 'BUFG buffer'),
      ('Vivado', _fpga(HarborFpgaVendor.vivado), true, 'BUFGCE buffer'),
      ('Vivado', _fpga(HarborFpgaVendor.vivado), false, 'BUFG buffer'),
      ('ECP5', _fpga(HarborFpgaVendor.ecp5), true, '.CE(enable)'),
      ('ECP5', _fpga(HarborFpgaVendor.ecp5), false, ".CE(1'b1)"),
      (
        'Cyclone IV',
        _fpga(HarborFpgaVendor.cyclone4),
        false,
        'cycloneive_clkctrl #(.clock_type("global clock"), '
            '.ena_register_mode("none")) buffer',
      ),
      ('sim', const HarborSimTarget(), true, 'enable_held <= enable;'),
      ('sim', const HarborSimTarget(), false, 'assign clk_out = clk;'),
    ];
    for (final (name, target, enable, cell) in cases) {
      test('$name, enable $enable', () async {
        final sv = await _sv(target, enable: enable);
        expect(sv, contains(cell));
        if (target is HarborFpgaTarget) {
          expect(sv, contains('(* keep = 1 *)'));
          expect(sv, isNot(contains('enable_held')));
        }
        if (target is HarborFpgaTarget &&
            target.vendor == HarborFpgaVendor.ecp5) {
          expect(sv, contains('DCCA buffer'));
        }
      });
    }
  });

  test('the primitive follows the target and the enable', () {
    String primitive(HarborDeviceTarget t, bool enable) =>
        HarborTargetClockBuffer(
          Logic(),
          target: t,
          enable: enable ? Logic() : null,
        ).primitive;
    expect(primitive(_fpga(HarborFpgaVendor.openXc7), true), 'BUFGCE');
    expect(primitive(_fpga(HarborFpgaVendor.openXc7), false), 'BUFG');
    expect(primitive(_fpga(HarborFpgaVendor.ecp5), false), 'DCCA');
    expect(primitive(_fpga(HarborFpgaVendor.ice40), false), 'SB_GB');
    expect(primitive(_fpga(HarborFpgaVendor.cyclone4), false), 'CLKCTRL');
    expect(primitive(const HarborSimTarget(), true), 'LATCH');
    expect(primitive(const HarborSimTarget(), false), 'WIRE');
  });

  test('an iCE40 buffer is an SB_GB', () async {
    final sv = await _sv(_fpga(HarborFpgaVendor.ice40), enable: false);
    expect(
      sv,
      contains(
        '(* keep = 1 *) SB_GB buffer (.USER_SIGNAL_TO_GLOBAL_BUFFER(clk), '
        '.GLOBAL_BUFFER_OUTPUT(clk_out));',
      ),
    );
    expect(sv, isNot(contains('enable')));
  });

  test('an iCE40 buffer refuses an enable', () {
    expect(
      () => HarborTargetClockBuffer(
        Logic(),
        target: _fpga(HarborFpgaVendor.ice40),
        enable: Logic(),
      ),
      throwsA(
        isA<UnsupportedError>().having(
          (e) => e.message,
          'message',
          contains('SB_GB has no enable pin'),
        ),
      ),
    );
  });

  test('a Cyclone IV buffer ties the unused pins', () async {
    final sv = await _sv(_fpga(HarborFpgaVendor.cyclone4), enable: false);
    expect(
      sv,
      contains(
        ".inclk({3'b0, clk}), .clkselect(2'b0), .ena(1'b1), "
        ".devclrn(1'b1), .devpor(1'b1), .outclk(clk_out)",
      ),
    );
  });

  test('a Cyclone IV buffer refuses an enable', () {
    expect(
      () => HarborTargetClockBuffer(
        Logic(),
        target: _fpga(HarborFpgaVendor.cyclone4),
        enable: Logic(),
      ),
      throwsA(
        isA<UnsupportedError>().having(
          (e) => e.message,
          'message',
          contains('ignores the enable pin of cycloneive_clkctrl'),
        ),
      ),
    );
  });

  test('an ASIC target gets the latch gate', () {
    final buffer = HarborTargetClockBuffer(
      Logic(),
      target: HarborAsicTarget(
        provider: Sky130Provider(pdkRoot: '/pdk/sky130A'),
        topCell: 'top',
      ),
      enable: Logic(),
    );
    expect(buffer.primitive, 'LATCH');
  });

  test('an enabled buffer has an enable port and a plain one has none', () {
    final gated = HarborTargetClockBuffer(
      Logic(),
      target: const HarborSimTarget(),
      enable: Logic(),
    );
    final plain = HarborTargetClockBuffer(
      Logic(),
      target: const HarborSimTarget(),
    );
    expect(gated.clockBufferEnable, same(gated.input('enable')));
    expect(plain.clockBufferEnable, isNull);
    expect(gated.definitionName, isNot(plain.definitionName));
  });

  for (final vendor in [HarborFpgaVendor.openXc7, HarborFpgaVendor.ecp5]) {
    test('the ${vendor.name} model gates the clock with no glitch', () async {
      final clk = Logic(name: 'clock')..put(0);
      final enable = Logic(name: 'enable')..put(1);
      final buffer = HarborTargetClockBuffer(
        clk,
        target: _fpga(vendor),
        enable: enable,
      );
      await buffer.build();
      final out = buffer.clockBufferOutput;
      final samples = <(int, int)>[];
      var rises = 0;
      out.posedge.listen((_) => rises++);
      void at(int time, void Function() action) =>
          Simulator.registerAction(time, action);
      void sample(int time) =>
          at(time, () => samples.add((time, out.value.toInt())));

      at(5, () => clk.put(1));
      sample(6);
      // A fall of the enable in a high phase keeps that phase whole.
      at(7, () => enable.put(0));
      sample(8);
      at(10, () => clk.put(0));
      sample(11);
      at(15, () => clk.put(1));
      sample(16);
      // A rise of the enable in a high phase does not start a pulse.
      at(17, () => enable.put(1));
      sample(18);
      at(20, () => clk.put(0));
      at(25, () => clk.put(1));
      sample(26);
      at(30, () => clk.put(0));
      sample(31);
      await Simulator.run();

      expect(samples, [
        (6, 1),
        (8, 1),
        (11, 0),
        (16, 0),
        (18, 0),
        (26, 1),
        (31, 0),
      ]);
      expect(rises, 2);
    });
  }
}
