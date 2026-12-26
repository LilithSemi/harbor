import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

const _spartan7 = HarborFpgaTarget.spartan7(device: 's50', package: 'csga324');

Future<HarborRegisterFile> _file(
  int entries,
  int width,
) async {
  final rf = HarborRegisterFile(
    numEntries: entries,
    numReadPorts: 1,
    reservedZero: false,
    dataWidth: width,
    byteWrite: true,
    target: _spartan7,
  );
  await rf.build();
  return rf;
}

void main() {
  tearDown(() async => Simulator.reset());

  test(
    'a 2048 word, 64-bit file uses four x18 blocks with no depth mux',
    () async {
      final sv = (await _file(2048, 64)).dumpSystemVerilog();
      expect(RegExp(r'RAMB36E1 #').allMatches(sv), hasLength(4));
      expect(sv, contains('.READ_WIDTH_B(18)'));
      expect(sv, isNot(contains('rfBramDepthQ')));
    },
  );

  test('a 512 word file keeps the x72 block', () async {
    final sv = (await _file(512, 64)).dumpSystemVerilog();
    expect(RegExp(r'RAMB36E1 #').allMatches(sv), hasLength(1));
    expect(sv, contains('.READ_WIDTH_A(72)'));
  });

  test('every write port reads the old word on a collision', () async {
    for (final f in [
      await _file(2048, 64),
      await _file(512, 64),
      await _file(1024, 64),
    ]) {
      final sv = f.dumpSystemVerilog();
      expect(sv, contains('READ_FIRST'));
      Simulator.reset();
    }
  });
}
