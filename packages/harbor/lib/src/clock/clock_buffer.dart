import 'package:rohd/rohd.dart';

/// A module that drives one clock from another clock with no phase shift,
/// such as a global clock buffer or a global clock gate.
///
/// A phase aligned clock domain comes from its source domain through one
/// such buffer at most. Make a module that wraps a buffer cell implement
/// this, so that the SoC can follow the clock through it.
abstract interface class HarborClockBuffer {
  /// The clock input port.
  Logic get clockBufferInput;

  /// The buffered clock output port.
  Logic get clockBufferOutput;
}
