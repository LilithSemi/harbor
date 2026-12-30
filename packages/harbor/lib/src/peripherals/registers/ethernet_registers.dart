import '../ethernet/eth_config.dart';
import '../ethernet/eth_dma_tx.dart' show HarborEthDmaTx;
import '../ethernet/eth_mdio.dart' show HarborEthMdio;
import '../ethernet/eth_regs.dart' show HarborEthReg;
import '../register_map.dart';

/// The registers of the Ethernet MAC. An option that [config] does not build
/// has no field and reads 0. [dmaAddressWidth] sets the ring base bits and
/// adds the ring HI registers when it is more than 32. [phyResetHold] is true
/// when the MAC holds the PHY reset after reset, so PHY_RESET reads 1.
/// [idelayCalibrates] is true when the RX inputs have an IDELAYCTRL, so
/// IDELAY_RDY reads 0 until it is calibrated.
HarborRegisterMap harborEthernetRegisters({
  required HarborEthernetConfig config,
  required int dmaAddressWidth,
  required bool phyResetHold,
  required bool idelayCalibrates,
}) {
  const ro = HarborAccess.ro;
  const wo = HarborAccess.wo;
  const w1c = HarborAccess.w1c;
  const w1s = HarborAccess.w1s;
  const live = HarborFieldSource.live;
  const write = HarborHook.write;
  const iw = HarborEthDmaTx.indexWidth;
  final aw = dmaAddressWidth;
  final caps = config.hwCaps;
  int cap(int bit, [int width = 1]) => (caps >> bit) & ((1 << width) - 1);
  final gig = config.maxSpeed == HarborEthSpeed.mbps1000;
  final gmii = config.phy == HarborEthPhy.gmii;
  final c45 = config.mdioC45;
  final lowBits = config.descBytes.bitLength - 1;
  final loW = (aw < 32 ? aw : 32) - lowBits;
  final hiW = aw > 32 ? aw - 32 : 0;

  HarborField capBit(String name, int bit, String what) => HarborField(
    name,
    bit: bit,
    access: ro,
    source: live,
    reset: cap(bit),
    description: what,
  );

  List<HarborRegister> ring(String n, int lo, String dir) {
    final up = n.toUpperCase();
    return [
      HarborRegister(
        '${up}_RING_LO',
        offset: lo,
        description:
            'Low word of the $dir ring base. A write that selects a byte of '
            'the field resets the ring and sets ${up}_TAIL to 0.',
        fields: [
          HarborField(
            'BASE',
            bit: lowBits,
            width: loW,
            source: live,
            hook: write,
            description:
                'Bits ${lowBits + loW - 1}:$lowBits of the ring base. The DMA '
                'takes the new base when it is idle.',
          ),
        ],
      ),
      if (hiW > 0)
        HarborRegister(
          '${up}_RING_HI',
          offset: lo + 4,
          description:
              'High word of the $dir ring base. A write that selects a byte '
              'of the field resets the ring and sets ${up}_TAIL to 0.',
          fields: [
            HarborField(
              'BASE',
              bit: 0,
              width: hiW,
              source: live,
              hook: write,
              description: 'Bits ${aw - 1}:32 of the ring base.',
            ),
          ],
        ),
      HarborRegister(
        '${up}_RING_SIZE',
        offset: lo + 8,
        description:
            'Size of the $dir ring. A write that selects a byte of the field '
            'resets the ring and sets ${up}_TAIL to 0.',
        fields: [
          const HarborField(
            'SIZE',
            bit: 0,
            width: 4,
            reset: 1,
            source: live,
            hook: write,
            description:
                'The ring has 2 to the power SIZE descriptors. A write of 0 '
                'gives 1, and a write of more than 12 gives 12.',
          ),
        ],
      ),
      HarborRegister(
        '${up}_TAIL',
        offset: lo + 12,
        description: 'Tail index of the $dir ring, written by the driver.',
        fields: [
          const HarborField(
            'TAIL',
            bit: 0,
            width: iw,
            source: live,
            hook: write,
            description:
                'The index after the last descriptor that the driver gives. '
                'It reads and drives the value masked to the ring size.',
          ),
        ],
      ),
      HarborRegister(
        '${up}_HEAD',
        offset: lo + 16,
        description: 'Head index of the $dir ring, moved by the DMA.',
        fields: [
          const HarborField(
            'HEAD',
            bit: 0,
            width: iw,
            access: ro,
            source: live,
            description: 'The index of the next descriptor that the DMA uses.',
          ),
        ],
      ),
    ];
  }

  HarborRegister counter(String name, int offset, String what) =>
      HarborRegister(
        name,
        offset: offset,
        description: '$what. The counter wraps at 2 to the power 32.',
        fields: [
          HarborField(
            'COUNT',
            bit: 0,
            width: 32,
            access: ro,
            source: live,
            description: what,
          ),
        ],
      );

  List<HarborField> intFields(HarborAccess access) => [
    for (final (name, bit, what) in [
      ('TX_DONE', 0, 'The TX DMA sent a frame with IRQ in a descriptor.'),
      ('RX_DONE', 1, 'The RX DMA wrote back a frame.'),
      ('TX_ERR', 2, 'The TX DMA wrote back an error code.'),
      ('RX_ERR', 3, 'The RX DMA wrote back an error code.'),
      ('RX_MISSED', 4, 'The RX side dropped a frame with no free descriptor.'),
    ])
      HarborField(
        name,
        bit: bit,
        access: access,
        description: access == w1c ? '$what Write 1 to clear it.' : what,
      ),
  ];

  return HarborRegisterMap(
    name: 'eth',
    description:
        'Ethernet MAC with descriptor ring DMA for TX and RX, an MDIO master '
        'and frame counters. HW_CAPS gives the options of this build.',
    size: HarborEthReg.windowBytes,
    registers: [
      const HarborRegister(
        'ID',
        offset: HarborEthReg.id,
        description: 'Identification.',
        fields: [
          HarborField(
            'ID',
            bit: 0,
            width: 32,
            access: ro,
            source: live,
            reset: HarborEthReg.idValue,
            description: 'The value 0x45544831, "ETH1" in ASCII.',
          ),
        ],
      ),
      HarborRegister(
        'HW_CAPS',
        offset: HarborEthReg.hwCaps,
        description: 'The options of this build.',
        fields: [
          capBit('MII', 0, 'The front end is MII.'),
          capBit('RMII', 1, 'The front end is RMII.'),
          capBit('RGMII', 2, 'The front end is RGMII.'),
          capBit('GIGABIT', 3, 'The MAC can run at 1000 Mbps.'),
          capBit('MC_HASH', 4, 'MC_HASH_LO and MC_HASH_HI are built.'),
          capBit('PROMISC', 5, 'CTRL PROMISC is built.'),
          capBit('PAUSE', 6, 'Pause frames. Not built, reads 0.'),
          capBit('RX_CSUM', 7, 'The RX side checks IPv4, TCP and UDP sums.'),
          capBit('PTP', 8, 'PTP timestamps. Not built, reads 0.'),
          capBit('C45', 9, 'The MDIO master can send clause 45 frames.'),
          capBit('GMII', 10, 'The front end is GMII.'),
          capBit('RX_PAD', 11, 'CTRL RX_PAD is built.'),
          HarborField(
            'DESC_SIZE',
            bit: 12,
            width: 4,
            access: ro,
            source: live,
            reset: cap(12, 4),
            description:
                'The descriptor size is 2 to the power DESC_SIZE bytes.',
          ),
          HarborField(
            'TX_FIFO',
            bit: 16,
            width: 7,
            access: ro,
            source: live,
            reset: cap(16, 7),
            description: 'The TX FIFO holds 2 to the power TX_FIFO bytes.',
          ),
          capBit('TX_CSUM', 23, 'TX checksum insert. Not built, reads 0.'),
          HarborField(
            'RX_FIFO',
            bit: 24,
            width: 8,
            access: ro,
            source: live,
            reset: cap(24, 8),
            description: 'The RX FIFO holds 2 to the power RX_FIFO bytes.',
          ),
        ],
      ),
      HarborRegister(
        'CTRL',
        offset: HarborEthReg.ctrl,
        description: 'Control.',
        fields: [
          const HarborField(
            'TX_EN',
            bit: 0,
            description: 'Enables the TX DMA.',
          ),
          const HarborField(
            'RX_EN',
            bit: 1,
            description: 'Enables the RX DMA and the RX MAC.',
          ),
          if (config.promiscuous)
            const HarborField(
              'PROMISC',
              bit: 2,
              source: live,
              hook: write,
              description: 'The RX filter keeps the frames for every address.',
            ),
          const HarborField(
            'KEEP_BAD',
            bit: 3,
            description:
                'The RX DMA writes frames with errors to the ring and does '
                'not drop them.',
          ),
          HarborField(
            'SPEED',
            bit: 4,
            width: gig ? 2 : 1,
            source: live,
            hook: write,
            description: gmii
                ? 'Link speed. The MAC applies a new speed only while TX and '
                      'RX are stopped, see STATUS TX_SPEED. It reads the '
                      'written value.'
                : 'Link speed. Change it only while STATUS TX_RUNNING and '
                      'RX_RUNNING are 0.',
            values: [
              const HarborFieldValue('MBPS_10', 0, '10 Mbps.'),
              const HarborFieldValue('MBPS_100', 1, '100 Mbps.'),
              if (gig) const HarborFieldValue('MBPS_1000', 2, '1000 Mbps.'),
            ],
          ),
          const HarborField(
            'DUPLEX',
            bit: 6,
            access: ro,
            source: live,
            reset: 1,
            description: 'Full duplex. The MAC has no half duplex.',
          ),
          const HarborField(
            'SOFT_RESET',
            bit: 7,
            access: w1s,
            source: live,
            hook: write,
            description:
                'Write 1 to reset the datapath. TX and RX stop, and when both '
                'DMAs are idle the reset occurs and the bit reads 0. The reset '
                'clears the tails, INT_STATUS and the STATUS ring errors.',
          ),
          HarborField(
            'PHY_RESET',
            bit: 8,
            access: w1s,
            source: live,
            reset: phyResetHold ? 1 : 0,
            hook: write,
            description:
                'Write 1 to hold the PHY reset for its hold time. It reads 1 '
                'while the PHY reset is on. A MAC with no hold time ignores '
                'the write.',
          ),
          if (config.rxHeadPad)
            const HarborField(
              'RX_PAD',
              bit: 9,
              source: live,
              hook: write,
              description:
                  'The RX DMA writes 2 bytes of 0 before each frame, so the IP '
                  'header starts on a 4-byte boundary. It applies from the '
                  'next frame.',
            ),
        ],
      ),
      HarborRegister(
        'STATUS',
        offset: HarborEthReg.status,
        description: 'Status.',
        fields: [
          const HarborField(
            'TX_RUNNING',
            bit: 0,
            access: ro,
            source: live,
            description: 'The TX DMA or the TX MAC is not stopped.',
          ),
          const HarborField(
            'RX_RUNNING',
            bit: 1,
            access: ro,
            source: live,
            description: 'The RX DMA or the RX MAC is not stopped.',
          ),
          const HarborField(
            'TX_RING_ERR',
            bit: 2,
            access: w1c,
            description:
                'The TX DMA stopped its ring on an error. Write 1 to clear it.',
          ),
          const HarborField(
            'RX_RING_ERR',
            bit: 3,
            access: w1c,
            description:
                'The RX DMA stopped its ring on an error. Write 1 to clear it.',
          ),
          const HarborField(
            'RX_CLK_LOST',
            bit: 4,
            access: w1c,
            source: live,
            hook: write,
            description:
                'The RX PHY clock stopped. Write 1 to clear it. A clock that '
                'is still lost sets it again after the watch time.',
          ),
          const HarborField(
            'TX_CLK_LOST',
            bit: 5,
            access: w1c,
            source: live,
            hook: write,
            description:
                'The TX PHY clock stopped. Write 1 to clear it. A clock that '
                'is still lost sets it again after the watch time.',
          ),
          const HarborField(
            'BUS_BAD_ID',
            bit: 6,
            access: ro,
            source: live,
            description:
                'The DMA port got a response with an unknown ID. The datapath '
                'reset clears it.',
          ),
          const HarborField(
            'BUS_W_LAST',
            bit: 7,
            access: ro,
            source: live,
            description:
                'The DMA port got a write burst with a bad last beat. The '
                'datapath reset clears it.',
          ),
          if (gmii) ...[
            const HarborField(
              'TX_SPEED',
              bit: 8,
              width: 2,
              access: ro,
              source: live,
              description:
                  'The speed that the TX side uses, with the CTRL SPEED codes.',
            ),
            const HarborField(
              'TX_STALL',
              bit: 10,
              access: ro,
              source: live,
              description:
                  'The TX side waits for its PHY clock at 10 or 100 Mbps and a '
                  'frame cannot end. Clear TX_EN and RX_EN and write SPEED '
                  '1000 Mbps.',
            ),
            HarborField(
              'IDELAY_RDY',
              bit: 11,
              access: ro,
              source: live,
              reset: idelayCalibrates ? 0 : 1,
              description:
                  'The IDELAYCTRL of the RX inputs is calibrated. It reads 1 '
                  'when the front end has none.',
            ),
          ],
          HarborField(
            'PHY_RESET',
            bit: 12,
            access: ro,
            source: live,
            reset: phyResetHold ? 1 : 0,
            description: 'The PHY reset is on.',
          ),
        ],
      ),
      HarborRegister(
        'INT_STATUS',
        offset: HarborEthReg.intStatus,
        description: 'Interrupt status. An event in the clock of a clear wins.',
        fields: intFields(w1c),
      ),
      HarborRegister(
        'INT_ENABLE',
        offset: HarborEthReg.intEnable,
        description: 'Interrupt enable. Bit n enables INT_STATUS bit n.',
        fields: intFields(HarborAccess.rw),
      ),
      const HarborRegister(
        'MAC_LO',
        offset: HarborEthReg.macLo,
        description:
            'Low word of the MAC address. Change it only while CTRL RX_EN is 0.',
        fields: [
          HarborField(
            'ADDR',
            bit: 0,
            width: 32,
            source: live,
            hook: write,
            description: 'Bits 31:0 of the MAC address.',
          ),
        ],
      ),
      const HarborRegister(
        'MAC_HI',
        offset: HarborEthReg.macHi,
        description:
            'High word of the MAC address. Change it only while CTRL RX_EN '
            'is 0.',
        fields: [
          HarborField(
            'ADDR',
            bit: 0,
            width: 16,
            source: live,
            hook: write,
            description: 'Bits 47:32 of the MAC address.',
          ),
        ],
      ),
      if (config.multicastHash) ...[
        const HarborRegister(
          'MC_HASH_LO',
          offset: HarborEthReg.mcHashLo,
          description: 'Low word of the multicast hash table.',
          fields: [
            HarborField(
              'HASH',
              bit: 0,
              width: 32,
              source: live,
              hook: write,
              description: 'Bits 31:0 of the 64-bit hash table.',
            ),
          ],
        ),
        const HarborRegister(
          'MC_HASH_HI',
          offset: HarborEthReg.mcHashHi,
          description: 'High word of the multicast hash table.',
          fields: [
            HarborField(
              'HASH',
              bit: 0,
              width: 32,
              source: live,
              hook: write,
              description: 'Bits 63:32 of the 64-bit hash table.',
            ),
          ],
        ),
      ],
      ...ring('tx', HarborEthReg.txRingLo, 'TX'),
      ...ring('rx', HarborEthReg.rxRingLo, 'RX'),
      HarborRegister(
        'MDIO_CTRL',
        offset: HarborEthReg.mdioCtrl,
        description: 'MDIO command.',
        fields: [
          const HarborField(
            'REG',
            bit: 0,
            width: 5,
            description: 'The PHY register address.',
          ),
          const HarborField(
            'PHY',
            bit: 5,
            width: 5,
            description: 'The PHY address.',
          ),
          const HarborField(
            'WRITE',
            bit: 10,
            description: '1 sends a write frame, 0 a read frame.',
          ),
          if (c45)
            const HarborField(
              'C45',
              bit: 11,
              description:
                  '1 sends clause 45 frames with DEVAD and MDIO_DATA ADDR.',
            ),
          const HarborField(
            'START',
            bit: 12,
            access: wo,
            source: live,
            hook: write,
            description:
                'Write 1 to send the frame. The MAC ignores it while BUSY '
                'is 1.',
          ),
          const HarborField(
            'BUSY',
            bit: 13,
            access: ro,
            source: live,
            description: 'A frame is in progress.',
          ),
          if (c45)
            const HarborField(
              'DEVAD',
              bit: 16,
              width: 5,
              description: 'The clause 45 device address.',
            ),
        ],
      ),
      HarborRegister(
        'MDIO_DATA',
        offset: HarborEthReg.mdioData,
        description: 'MDIO data.',
        fields: [
          const HarborField(
            'DATA',
            bit: 0,
            width: 16,
            source: live,
            hook: write,
            description:
                'The data of a write frame. After a read frame it holds the '
                'result.',
          ),
          if (c45)
            const HarborField(
              'ADDR',
              bit: 16,
              width: 16,
              description: 'The clause 45 register address.',
            ),
        ],
      ),
      const HarborRegister(
        'MDIO_DIV',
        offset: HarborEthReg.mdioDiv,
        description: 'MDC divider.',
        fields: [
          HarborField(
            'DIV',
            bit: 0,
            width: HarborEthMdio.divWidth,
            reset: HarborEthReg.mdioDivReset,
            description:
                'MDC is the clock divided by 2 times (DIV + 1). A frame uses '
                'the value of its start.',
          ),
        ],
      ),
      counter(
        'TX_FRAMES',
        HarborEthReg.txFrames,
        'Frames that the TX MAC sent',
      ),
      counter(
        'RX_FRAMES',
        HarborEthReg.rxFrames,
        'Good frames that the RX MAC received',
      ),
      counter(
        'RX_FCS_ERR',
        HarborEthReg.rxFcsErr,
        'Received frames with a bad FCS',
      ),
      counter(
        'RX_MISSED',
        HarborEthReg.rxMissed,
        'Frames dropped with no free descriptor',
      ),
      counter(
        'RX_OVERFLOW',
        HarborEthReg.rxOverflow,
        'Frames dropped on a full RX FIFO',
      ),
      counter(
        'RX_RUNT',
        HarborEthReg.rxRunt,
        'Received frames shorter than 64 bytes',
      ),
      counter(
        'RX_OVERSIZE',
        HarborEthReg.rxOversize,
        'Received frames longer than 1522 bytes',
      ),
    ],
  );
}
