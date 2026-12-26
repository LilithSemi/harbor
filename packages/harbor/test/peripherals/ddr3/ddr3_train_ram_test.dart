import 'package:harbor/src/peripherals/ddr3/ddr3_train.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

void main() {
  tearDown(Simulator.reset);

  test('an X write enable turns every entry into X', () async {
    final clk = Logic(name: 'clk');
    final we = Logic(name: 'we');
    final wa = Logic(name: 'wa', width: 2);
    final wd = Logic(name: 'wd', width: 8);
    final ra = Logic(name: 'ra', width: 2);
    final ram = Ddr3TrainRam(
      clk,
      width: 8,
      depth: 4,
      wrEn: we,
      wrAddr: wa,
      wrData: wd,
      rdAddr: ra,
    );
    await ram.build();
    var seen = <LogicValue>[];
    void tick(int t, void Function() set) {
      Simulator.registerAction(t, set);
      Simulator.registerAction(t + 5, () => clk.put(1));
      Simulator.registerAction(t + 8, () => clk.put(0));
    }

    Simulator.registerAction(0, () {
      clk.put(0);
      we.put(1);
      wa.put(1);
      wd.put(0x5a);
      ra.put(1);
    });
    tick(10, () {});
    Simulator.registerAction(30, () => seen.add(ram.rdData.value));
    tick(40, () => we.put(LogicValue.x));
    Simulator.registerAction(60, () => seen.add(ram.rdData.value));
    Simulator.setMaxSimTime(100);
    await Simulator.run();
    expect(seen[0].toInt(), 0x5a);
    expect(seen[1].isValid, isFalse);
  });
}
