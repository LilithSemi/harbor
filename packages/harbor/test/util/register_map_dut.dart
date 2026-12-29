import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

/// A device that is only one register block. Each readable live field gets
/// an input `live_<key>_<field>`, each hooked register the outputs
/// `rd_<key>` and `wr_<key>`, each window `win_<name>_data` (input),
/// `win_<name>_rd` and `win_<name>_wr`, and each path in [sets] or [clears]
/// an input `set_<key>_<field>` or `clr_<key>_<field>`. A register with a
/// read hook also gets `rx_<key>` (exact read), and one with a write hook
/// `wd_<key>` (write data) and `wl_<key>` (write lanes, bit k for byte k).
/// `any_rd` and `any_wr` give [HarborRegisterBlock.anyRead] and
/// [HarborRegisterBlock.anyWrite]. Names are lowercase with `[i]` written as
/// `_i`.
class RegisterMapDut extends BridgeModule {
  final HarborRegisterMap map;
  late final BusSlavePort bus;
  late final HarborRegisterBlock block;

  static String portName(String s) => s
      .toLowerCase()
      .replaceAll('[', '_')
      .replaceAll(']', '')
      .replaceAll('.', '_');

  RegisterMapDut(
    this.map, {
    HarborFabricKind kind = HarborFabricKind.wishbone,
    int dataWidth = 32,
    List<String> sets = const [],
    List<String> clears = const [],
  }) : super(
         'RegisterMapDut_${map.name}_${kind.name}_$dataWidth',
         name: 'dut',
       ) {
    Logic inPort(String n, {int width = 1}) {
      createPort(n, PortDirection.input, width: width);
      return input(n);
    }

    final clk = inPort('clk');
    bus = BusSlavePort.create(
      module: this,
      name: 'bus',
      kind: kind,
      addressWidth: map.size.bitLength - 1,
      dataWidth: dataWidth,
      clk: clk,
      reset: inPort('reset'),
      useErr: map.splitWriteError,
    );
    final hwSet = <String, Logic>{
      for (final p in sets)
        p: inPort('set_${portName(p)}', width: map.resolve(p).field.width),
    };
    final hwClear = <String, Logic>{
      for (final p in clears)
        p: inPort('clr_${portName(p)}', width: map.resolve(p).field.width),
    };
    block = map.build(bus, clk, bus.reset, hwSet: hwSet, hwClear: hwClear);
    addOutput('any_rd') <= block.anyRead;
    addOutput('any_wr') <= block.anyWrite;
    for (final r in map.registers) {
      for (var i = 0; i < r.count; i++) {
        final key = map.keyOf(r, i);
        for (final f in r.fields) {
          if (f.source == HarborFieldSource.live && f.access.readable) {
            block.live('${r.name}.${f.name}', index: i) <=
                inPort(
                  'live_${portName(key)}_${portName(f.name)}',
                  width: f.width,
                );
          }
        }
        final n = portName(key);
        if (r.readHook) {
          addOutput('rd_$n') <= block.readStrobe(r.name, index: i);
          addOutput('rx_$n') <= block.readExact(r.name, index: i);
        }
        if (r.writeHook) {
          final bytes = map.bytesOf(r);
          addOutput('wr_$n') <= block.writeStrobe(r.name, index: i);
          addOutput('wd_$n', width: bytes * 8) <=
              block.writeData(r.name, index: i);
          addOutput('wl_$n', width: bytes) <=
              [
                for (var k = 0; k < bytes; k++)
                  block.writeLane(r.name, k, index: i),
              ].rconcat();
        }
      }
    }
    for (final w in map.windows) {
      final n = portName(w.name);
      block.windowData(w.name) <= inPort('win_${n}_data', width: dataWidth);
      addOutput('win_${n}_rd') <= block.windowRead(w.name);
      addOutput('win_${n}_wr') <= block.windowWrite(w.name);
    }
    block.checkDriven();
  }
}
