import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../arith/fpu_config.dart' show harborStableDefinitionName;
import '../bus/bus.dart';
import '../bus/bus_slave_port.dart';
import '../soc/device_tree.dart';
import '../soc/svd.dart';
import 'registers/trng_registers.dart';

/// Configuration for [HarborTrng].
class HarborTrngConfig {
  /// Base address in the SoC memory map.
  final int baseAddress;

  /// Deterministic seed for the DRBG.
  ///
  /// When non-zero the generator produces a repeatable, deterministic
  /// stream (a 32-bit xorshift seeded with [seed]) so that simulation is
  /// reproducible. When zero the generator continuously reseeds itself
  /// from the entropy pool fed by the raw `noise` input.
  final int seed;

  const HarborTrngConfig({required this.baseAddress, this.seed = 0});
}

/// Reusable hardware True Random Number Generator block.
///
/// A raw 1-bit `noise` input (driven by a PDK ring-oscillator or other
/// physical entropy source on ASIC, or an LFSR/metastable source on FPGA)
/// feeds an entropy pool. A deterministic DRBG (a 32-bit xorshift) is
/// reseeded from that pool and produces the random words read back through
/// the bus. SP 800-90B style continuous health tests
/// (repetition-count + adaptive-proportion) watch the raw noise source and
/// raise a failure flag when it appears stuck or unhealthy.
///
/// Register map. The bus is 32 or 64 bits wide. STATUS is in the next bus
/// word after RAND, so it is at 0x08 on a 64-bit bus:
/// - `0x00 RAND`   (read-only) next DRBG output word, reading advances the
///   generator.
/// - `0x04 STATUS` (read-only) bit0 = ready, bit1 = health-test failed.
///
/// When [HarborTrngConfig.seed] is non-zero the DRBG runs as a pure
/// deterministic xorshift stream so simulation is repeatable. The entropy
/// pool still tracks the noise source for the health tests but does not
/// perturb the output.
class HarborTrng extends BridgeModule
    with HarborDeviceTreeNodeProvider, HarborSvdPeripheralProvider {
  /// Configuration.
  final HarborTrngConfig config;

  final int _busDataWidth;

  /// Wishbone slave bus.
  late final BusSlavePort bus;

  /// Raw 1-bit entropy input (ring oscillator / metastable source).
  Logic get noise => input('noise');

  // Repetition-count health test: a stuck source repeating the same bit for
  // this many consecutive samples is declared unhealthy (SP 800-90B style
  // cutoff for a 1-bit source). The cutoff is the true identical-sample run
  // length: a run of exactly [_repetitionCutoff] identical samples trips it.
  static const int _repetitionCutoff = 64;

  // Adaptive-proportion health test: over a window of [_apWindow] samples, if
  // more than [_apCutoff] match the window reference the source is unhealthy.
  static const int _apWindow = 512;
  static const int _apCutoff = 500;

  static int _checkWidth(int width) {
    if (width != 32 && width != 64) {
      throw ArgumentError.value(
        width,
        'busDataWidth',
        'the TRNG bus is 32 or 64 bits wide',
      );
    }
    return width;
  }

  HarborTrng(
    this.config, {
    HarborFabricKind fabricKind = HarborFabricKind.wishbone,
    bool crossFabricClock = false,
    int? busDataWidth,
    String? name,
  }) : _busDataWidth = _checkWidth(busDataWidth ?? 32),
       super(
         harborStableDefinitionName('HarborTrng', [
           ...BusSlavePort.definitionNameParts(
             kind: fabricKind,
             addressWidth: (busDataWidth ?? 32) >= 64 ? 32 : 12,
             dataWidth: busDataWidth ?? 32,
             cross: crossFabricClock,
           ),
           if (config.seed != 0) 'sd${config.seed.toRadixString(16)}',
         ]),
         name: name ?? 'trng',
       ) {
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);

    // Raw entropy input pin (PDK ring-oscillator attaches here).
    createPort('noise', PortDirection.input);

    // On a >=64-bit fabric the SEP's 64-bit master places a 32-bit access's data
    // on the lane selected by the byte offset, so registers must be 8-BYTE
    // STRIDED (each on the low 32 lanes, distinct by ADR) and BYTE-addressed,
    // matching harbor's CLINT and the Albion subsystems. On the 32-bit bus we
    // keep the original WORD-addressed 4-byte map so existing users are
    // unaffected. The register logic always uses the low 32 data lanes.
    final wide = (busDataWidth ?? 32) >= 64;
    bus = BusSlavePort.create(
      module: this,
      name: 'bus',
      kind: fabricKind,
      clk: input('clk'),
      reset: input('reset'),
      addressWidth: wide ? 32 : 12,
      dataWidth: busDataWidth ?? 32,
      fabricClock: BusSlavePort.fabricClockInputs(
        this,
        cross: crossFabricClock,
      ),
    );

    final clk = input('clk');
    final reset = bus.reset;
    final noiseBit = input('noise');

    final regs = harborTrngRegisters(
      dataWidth: busDataWidth ?? 32,
    ).build(bus, clk, reset);

    // DRBG state (xorshift32).
    final state = Logic(name: 'drbg_state', width: 32);

    // Entropy pool: shift register fed one raw noise bit per clock.
    final pool = Logic(name: 'entropy_pool', width: 32);

    // Readiness: high one cycle after reset deasserts.
    final ready = Logic(name: 'ready');

    // Health test state.
    final repCount = Logic(
      name: 'rep_count',
      width: _repetitionCutoff.bitLength,
    );
    final lastSample = Logic(name: 'last_sample');
    final apCounter = Logic(name: 'ap_counter', width: _apWindow.bitLength);
    final apMatches = Logic(name: 'ap_matches', width: _apWindow.bitLength);
    final apRef = Logic(name: 'ap_ref');
    final healthFailed = Logic(name: 'health_failed');

    // Seed used at reset: deterministic when configured, else a fixed
    // non-zero default that the entropy pool then perturbs.
    final seedValue = config.seed != 0 ? config.seed : 0x1;
    final deterministic = config.seed != 0;

    // Next xorshift32 value of [state].
    Logic xorshift(Logic s) {
      final a = s ^ (s << 13);
      final b = a ^ (a >>> 17);
      final c = b ^ (b << 5);
      return c;
    }

    regs.live('RAND.VALUE') <= state;
    regs.live('STATUS.READY') <= ready;
    regs.live('STATUS.HEALTH_FAIL') <= healthFailed;
    regs.checkDriven();
    final advance = regs.readStrobe('RAND');

    Sequential(clk, [
      If(
        reset,
        then: [
          state < Const(seedValue, width: 32),
          pool < Const(0, width: 32),
          ready < Const(0),
          repCount < Const(0, width: repCount.width),
          lastSample < Const(0),
          apCounter < Const(0, width: apCounter.width),
          apMatches < Const(0, width: apMatches.width),
          apRef < Const(0),
          healthFailed < Const(0),
        ],
        orElse: [
          ready < Const(1),

          // Shift the raw noise bit into the entropy pool every cycle.
          pool < [pool.getRange(0, 31), noiseBit].concat(),

          // Repetition-count: count consecutive identical samples. [repCount]
          // holds the length of the current identical-sample run (a fresh run
          // starts at 1). When this sample matches the previous one the run
          // grows, the test trips once the run reaches [_repetitionCutoff]
          // samples, so the constant is the true run length that fails.
          If(
            noiseBit.eq(lastSample),
            then: [
              If(
                repCount.lt(Const(_repetitionCutoff, width: repCount.width)),
                then: [repCount < repCount + 1],
              ),
              If(
                (repCount + 1).gte(
                  Const(_repetitionCutoff, width: repCount.width),
                ),
                then: [healthFailed < Const(1)],
              ),
            ],
            orElse: [repCount < Const(1, width: repCount.width)],
          ),
          lastSample < noiseBit,

          // Adaptive-proportion: over a window, count matches to a reference.
          If(
            apCounter.eq(Const(0, width: apCounter.width)),
            then: [
              // Start a new window: latch reference, reset counters.
              apRef < noiseBit,
              apMatches < Const(0, width: apMatches.width),
              apCounter < Const(1, width: apCounter.width),
            ],
            orElse: [
              If(noiseBit.eq(apRef), then: [apMatches < apMatches + 1]),
              If(
                apCounter.gte(Const(_apWindow - 1, width: apCounter.width)),
                then: [
                  // Window complete: evaluate and restart.
                  If(
                    apMatches.gte(Const(_apCutoff, width: apMatches.width)),
                    then: [healthFailed < Const(1)],
                  ),
                  apCounter < Const(0, width: apCounter.width),
                ],
                orElse: [apCounter < apCounter + 1],
              ),
            ],
          ),

          // A RAND read moves the generator. In noise mode the entropy pool
          // enters the next word. xorshift(0) is 0, so noise mode sets bit 0
          // to keep the state from locking at zero. Seeded mode keeps the
          // plain xorshift stream.
          If(
            advance,
            then: [
              state <
                  (deterministic
                      ? xorshift(state)
                      : (xorshift(state) ^ pool) | Const(1, width: 32)),
            ],
          ),
        ],
      ),
    ]);
  }

  @override
  HarborDeviceTreeNode get dtNode => HarborDeviceTreeNode(
    compatible: ['lilithsemi,harbor-trng'],
    reg: BusAddressRange(config.baseAddress, 0x1000),
    properties: {
      'lilithsemi,seeded': config.seed != 0 ? 1 : 0,
      '#address-cells': 1,
      '#size-cells': 1,
    },
  );

  @override
  HarborSvdPeripheral get svdPeripheral => HarborSvdPeripheral(
    name: 'TRNG',
    baseAddress: config.baseAddress,
    size: 0x1000,
    description: 'Random number source',
    registers: harborTrngRegisters(dataWidth: _busDataWidth),
  );
}
