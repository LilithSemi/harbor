import '../register_map.dart';

/// The registers of the RISC-V PLIC with [sources] sources, source 0 included,
/// and [contexts] contexts.
///
/// Source 0 has no priority register. A read of its address gives 0 and a
/// write does nothing.
///
/// The enable bits of a context start at one word per 32 sources. A last word
/// that holds fewer than 32 sources is its own register, so the bits of
/// sources that do not exist are not storage. That register is named
/// ENABLE_C<c>_LAST when the context has full words too.
HarborRegisterMap harborPlicRegisters({
  required int sources,
  required int contexts,
  required int priorityBits,
}) {
  final words = (sources + 31) ~/ 32;
  final fullWords = sources ~/ 32;
  final tailBits = sources % 32;
  const live = HarborFieldSource.live;
  return HarborRegisterMap(
    name: 'plic',
    description:
        'Platform-level interrupt controller to the RISC-V PLIC specification. '
        'Source 0 is not an interrupt.',
    size: 0x4000000,
    registers: [
      if (sources > 1)
        HarborRegister(
          'PRIORITY',
          offset: 0x000004,
          count: sources - 1,
          stride: 4,
          description: 'Priority of one source.',
          fields: [
            HarborField(
              'PRIORITY',
              bit: 0,
              width: priorityBits,
              description: 'Priority. 0 turns the source off.',
            ),
          ],
        ),
      HarborRegister(
        'PENDING',
        offset: 0x001000,
        count: words,
        stride: 4,
        description: 'Pending bits of 32 sources.',
        fields: const [
          HarborField(
            'PENDING',
            bit: 0,
            width: 32,
            access: HarborAccess.ro,
            source: live,
            description: 'Bit n is 1 when source n is pending.',
          ),
        ],
      ),
      for (var c = 0; c < contexts; c++) ...[
        if (fullWords > 0)
          HarborRegister(
            'ENABLE_C$c',
            offset: 0x002000 + c * 0x80,
            count: fullWords,
            stride: 4,
            description: 'Enable bits of context $c for 32 sources.',
            fields: const [
              HarborField(
                'ENABLE',
                bit: 0,
                width: 32,
                description: 'Bit n enables source n.',
              ),
            ],
          ),
        if (tailBits > 0)
          HarborRegister(
            fullWords > 0 ? 'ENABLE_C${c}_LAST' : 'ENABLE_C$c',
            offset: 0x002000 + c * 0x80 + fullWords * 4,
            description:
                'Enable bits of context $c for the last $tailBits sources.',
            fields: [
              HarborField(
                'ENABLE',
                bit: 0,
                width: tailBits,
                description: 'Bit n enables source n.',
              ),
            ],
          ),
      ],
      HarborRegister(
        'THRESHOLD',
        offset: 0x200000,
        count: contexts,
        stride: 0x1000,
        description: 'Priority threshold of one context.',
        fields: [
          HarborField(
            'THRESHOLD',
            bit: 0,
            width: priorityBits,
            description:
                'Only a priority more than this value interrupts the context.',
          ),
        ],
      ),
      HarborRegister(
        'CLAIM',
        offset: 0x200004,
        count: contexts,
        stride: 0x1000,
        description: 'Claim and complete of one context.',
        fields: const [
          HarborField(
            'ID',
            bit: 0,
            width: 32,
            source: live,
            hook: HarborHook.both,
            description:
                'A read gives the pending source with the highest priority and '
                'claims it. A write of the ID completes the source.',
          ),
        ],
      ),
    ],
  );
}
