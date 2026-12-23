import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

class _Wrap extends Module {
  _Wrap() : super(name: 'icap_wrap') {
    final clk = addInput('clk', Logic());
    final csib = addInput('csib', Logic());
    final rdwrb = addInput('rdwrb', Logic());
    final data = addInput('data', Logic(width: 32), width: 32);
    XilinxIcape2(clk: clk, csib: csib, rdwrb: rdwrb, data: data);
  }
}

void main() {
  test('ICAPE2 emits a 32-bit leaf instance', () async {
    final top = _Wrap();
    await top.build();
    final sv = SynthBuilder(
      top,
      SystemVerilogSynthesizer(),
    ).getSynthFileContents().map((f) => f.contents).join('\n');
    expect(sv, contains('ICAPE2'));
    expect(sv, contains('.ICAP_WIDTH("X32")'));
    expect(sv, contains('.CSIB(csib)'));
    expect(sv, contains('.RDWRB(rdwrb)'));
  });
}
