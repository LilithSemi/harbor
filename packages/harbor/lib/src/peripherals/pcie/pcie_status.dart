import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../../arith/fpu_config.dart' show harborStableDefinitionName;
import '../../bus/bus.dart';
import '../../bus/bus_slave_port.dart';
import '../../clock/cdc.dart';
import '../../soc/device_tree.dart';

/// Read-only status registers of a PCIe endpoint, for the SoC.
///
/// Each register is 32 bits in its own 64-bit slot. Writes are ignored and an
/// offset past the registers reads 0.
///
/// - 0x00: ID, [identifier].
/// - 0x08: CAPS, the value of [caps].
/// - 0x10 and up: one register for each input word, in the order of `words`,
///   then one register for each word of `fabricWords`, then one register for
///   each word of `trailingWords`.
///
/// The words come from the user clock. A read of a word starts a request and
/// acknowledge handshake with the user clock. The user clock captures the
/// word in one step, so a counter or a state field never reads torn. The
/// read waits for the handshake, which takes a few cycles of both clocks.
/// When the user clock does not run, the read ends after 1023 cycles of the
/// SoC clock and returns 0xFFFFFFFF.
///
/// With [wideWord], that word and the next one are the low and the high half
/// of one 64-bit value. A read of the low half captures both halves, and a
/// read of the high half returns the capture of the last low half read.
/// Software reads the low half first.
///
/// The `trailingWords` come from the user clock and read like `words`.
///
/// The `fabricWords` come from the SoC clock. A read returns them in the next
/// cycle with no handshake.
class HarborPcieStatus extends BridgeModule
    with HarborDeviceTreeNodeProvider, HarborNarrowSlaveOk {
  /// Value of the ID register, "HPCE".
  static const identifier = 0x48504345;

  /// Offset of the first status word.
  static const firstWordOffset = 0x10;

  /// Address of the first register in the SoC memory map.
  final int baseAddress;

  /// Number of status words from the user clock.
  final int wordCount;

  /// Number of status words from the SoC clock.
  final int fabricWordCount;

  /// Number of status words from the user clock after the SoC clock words.
  final int trailingWordCount;

  /// The value of the CAPS register.
  final int caps;

  /// Index of the low half of a 64-bit word, or null for none.
  final int? wideWord;

  /// Device tree properties of the node.
  final Map<String, Object> dtProperties;

  /// Bus slave port.
  late final BusSlavePort bus;

  HarborPcieStatus({
    required this.baseAddress,
    required Logic userClk,
    required List<Logic> words,
    List<Logic> fabricWords = const [],
    List<Logic> trailingWords = const [],
    required this.caps,
    this.wideWord,
    this.dtProperties = const {},
    HarborFabricKind fabricKind = HarborFabricKind.wishbone,
    int busDataWidth = 32,
    String? name,
  }) : wordCount = words.length,
       fabricWordCount = fabricWords.length,
       trailingWordCount = trailingWords.length,
       super(
         harborStableDefinitionName('HarborPcieStatus', [
           ...BusSlavePort.definitionNameParts(
             kind: fabricKind,
             addressWidth: 12,
             dataWidth: busDataWidth,
           ),
           'w${words.length}',
           if (fabricWords.isNotEmpty) 'f${fabricWords.length}',
           if (trailingWords.isNotEmpty) 't${trailingWords.length}',
           if (wideWord != null) 'wide$wideWord',
         ]),
         name: name ?? 'pcie',
       ) {
    final slots = words.length + fabricWords.length + trailingWords.length;
    if (slots * 8 + firstWordOffset > 0x1000) {
      throw ArgumentError.value(words.length, 'words', 'do not fit 4 KB');
    }
    for (final w in [...words, ...fabricWords, ...trailingWords]) {
      if (w.width != 32) {
        throw ArgumentError.value(w.width, 'words', 'each word is 32 bits');
      }
    }
    final wide = wideWord;
    if (wide != null && (wide < 0 || wide + 1 >= words.length)) {
      throw ArgumentError.value(wide, 'wideWord', 'needs a word after it');
    }
    createPort('clk', PortDirection.input);
    createPort('reset', PortDirection.input);
    userClk = addInput('user_clk', userClk);
    final inputs = [
      for (var i = 0; i < words.length; i++)
        addInput('status_$i', words[i], width: 32),
      for (var i = 0; i < trailingWords.length; i++)
        addInput('trailing_status_$i', trailingWords[i], width: 32),
    ];
    final fabricInputs = [
      for (var i = 0; i < fabricWords.length; i++)
        addInput('fabric_status_$i', fabricWords[i], width: 32),
    ];

    bus = BusSlavePort.create(
      module: this,
      name: 'bus',
      kind: fabricKind,
      clk: input('clk'),
      reset: input('reset'),
      addressWidth: 12,
      dataWidth: busDataWidth,
    );
    final clk = input('clk');
    final reset = bus.reset;
    final dw = busDataWidth;
    final idxWidth = inputs.length < 2 ? 1 : (inputs.length - 1).bitLength;
    int slotOf(int i) => i < words.length ? i : i + fabricWords.length;

    final req = Logic(name: 'snap_req');
    final waiting = Logic(name: 'snap_wait');
    final idx = Logic(name: 'snap_idx', width: idxWidth);
    final timeout = Logic(name: 'snap_timeout', width: 10);
    final userAck = Logic(name: 'snap_user_ack');
    final low = Logic(name: 'snap_low', width: 32);
    final high = Logic(name: 'snap_high', width: 32);

    final ackSync = HarborCdcSync(name: 'snap_ack_sync');
    addSubModule(ackSync);
    ackSync.input('async_in').srcConnection! <= userAck;
    ackSync.input('dst_clk').srcConnection! <= clk;
    ackSync.input('dst_reset').srcConnection! <= reset;
    final reqSync = HarborCdcSync(name: 'snap_req_sync', powerUpValue: 0);
    addSubModule(reqSync);
    reqSync.input('async_in').srcConnection! <= req;
    reqSync.input('dst_clk').srcConnection! <= userClk;
    reqSync.input('dst_reset').srcConnection! <= Const(0);

    // The user side has no reset, so a held user reset cannot block a read.
    harborSimPowerUp(userClk, [userAck, low, high]);
    Sequential(userClk, [
      If(
        reqSync.syncOut & ~userAck,
        then: [
          userAck < Const(1),
          Case(
            idx,
            [
              for (var i = 0; i < inputs.length; i++)
                CaseItem(Const(i, width: idxWidth), [
                  low < inputs[i],
                  if (wide == i) high < inputs[i + 1],
                ]),
            ],
            defaultItem: [low < Const(0, width: 32)],
          ),
        ],
        orElse: [
          If(~reqSync.syncOut, then: [userAck < Const(0)]),
        ],
      ),
    ]);

    final addr = bus.windowAddr(0x1000);
    Logic at(int offset) => addr.eq(Const(offset, width: 12));
    final snapped = [
      for (var i = 0; i < inputs.length; i++)
        if (wide == null || i != wide + 1) i,
    ];
    final wordHit = snapped.isEmpty
        ? Const(0)
        : snapped
              .map((i) => at(firstWordOffset + 8 * slotOf(i)))
              .reduce((a, b) => a | b);
    final inFlight = waiting | (bus.stb & ~bus.ack & wordHit);
    final expired = inFlight & timeout.eq(Const(0x3ff, width: 10));
    final free = ~req & ~ackSync.syncOut;

    Sequential(clk, [
      If(
        reset,
        then: [
          bus.ack < Const(0),
          bus.dataOut < Const(0, width: dw),
          req < Const(0),
          waiting < Const(0),
          idx < Const(0, width: idxWidth),
          timeout < Const(0, width: 10),
        ],
        orElse: [
          bus.ack < Const(0),
          bus.dataOut < Const(0, width: dw),
          If(
            inFlight,
            then: [timeout < timeout + 1],
            orElse: [timeout < Const(0, width: 10)],
          ),
          If(
            bus.stb & ~bus.ack & ~waiting,
            then: [
              bus.ack < Const(1),
              Case(addr, [
                CaseItem(Const(0x00, width: 12), [
                  bus.dataOut < Const(identifier, width: 32).zeroExtend(dw),
                ]),
                CaseItem(Const(0x08, width: 12), [
                  bus.dataOut < Const(caps, width: 32).zeroExtend(dw),
                ]),
                for (final i in snapped)
                  CaseItem(Const(firstWordOffset + 8 * slotOf(i), width: 12), [
                    bus.ack < Const(0),
                    If(
                      free,
                      then: [
                        req < Const(1),
                        waiting < Const(1),
                        idx < Const(i, width: idxWidth),
                      ],
                    ),
                  ]),
                for (final (j, w) in fabricInputs.indexed)
                  CaseItem(
                    Const(firstWordOffset + 8 * (words.length + j), width: 12),
                    [bus.dataOut < w.zeroExtend(dw)],
                  ),
                if (wide != null)
                  CaseItem(Const(firstWordOffset + 8 * (wide + 1), width: 12), [
                    bus.dataOut < high.zeroExtend(dw),
                  ]),
              ]),
            ],
          ),
          If(
            waiting & ackSync.syncOut,
            then: [
              req < Const(0),
              waiting < Const(0),
              bus.ack < Const(1),
              bus.dataOut < low.zeroExtend(dw),
            ],
          ),
          If(
            expired,
            then: [
              req < Const(0),
              waiting < Const(0),
              bus.ack < Const(1),
              bus.dataOut < Const(0xffffffff, width: 32).zeroExtend(dw),
            ],
          ),
        ],
      ),
    ]);
  }

  @override
  HarborDeviceTreeNode get dtNode => HarborDeviceTreeNode(
    compatible: ['harbor,pcie-endpoint'],
    reg: BusAddressRange(baseAddress, 0x1000),
    properties: dtProperties,
  );
}
