import 'package:rohd/rohd.dart';

/// Simulation model of [XilinxIcape2] that watches for the IPROG sequence.
///
/// It follows the write stream after the sync word. A write of IPROG to the
/// CMD register sets [iprog]. [wordCount] counts the words written. The real
/// primitive reloads the device, and this model only records what it saw.
class Icape2SimModel extends Module {
  /// High after an IPROG command.
  Logic get iprog => output('iprog');

  /// The number of words written since reset.
  Logic get wordCount => output('word_count');

  /// The CMD register write header, with the bytes bit-swapped.
  static const cmdWriteWord = 0x0C000180;

  /// The sync word, with the bytes bit-swapped.
  static const syncWord = 0x5599AA66;

  /// The IPROG command, with the bytes bit-swapped.
  static const iprogWord = 0x000000F0;

  Icape2SimModel({
    required Logic clk,
    required Logic csib,
    required Logic rdwrb,
    required Logic data,
    Logic? reset,
    super.name = 'icape2_sim',
  }) {
    clk = addInput('CLK', clk);
    csib = addInput('CSIB', csib);
    rdwrb = addInput('RDWRB', rdwrb);
    data = addInput('I', data, width: 32);
    reset = addInput('RST', reset ?? Const(0));
    addOutput('iprog');
    addOutput('word_count', width: 8);

    final synced = Logic(name: 'synced');
    final expectCmd = Logic(name: 'expect_cmd');
    final seenIprog = Logic(name: 'seen_iprog');
    final count = Logic(name: 'count', width: 8);

    iprog <= seenIprog;
    wordCount <= count;

    Sequential(clk, reset: reset, [
      If(
        ~csib & ~rdwrb,
        then: [
          count < count + 1,
          If(
            data.eq(Const(syncWord, width: 32)),
            then: [synced < Const(1)],
            orElse: [
              If(
                synced,
                then: [
                  expectCmd < data.eq(Const(cmdWriteWord, width: 32)),
                  If(
                    expectCmd & data.eq(Const(iprogWord, width: 32)),
                    then: [seenIprog < Const(1)],
                  ),
                ],
              ),
            ],
          ),
        ],
      ),
    ]);
  }
}
