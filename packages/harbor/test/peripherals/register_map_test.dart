import 'package:harbor/harbor.dart';
import 'package:test/test.dart';

const _ok = HarborRegisterMap(
  name: 'demo',
  description: 'Demo device.',
  size: 0x1000,
  banks: [
    HarborRegisterBank(
      'LOW',
      select: 'CTRL.BANK',
      value: 0,
      description: 'CTRL BANK is 0.',
    ),
    HarborRegisterBank(
      'HIGH',
      select: 'CTRL.BANK',
      value: 1,
      description: 'CTRL BANK is 1.',
    ),
  ],
  registers: [
    HarborRegister(
      'CTRL',
      offset: 0x00,
      description: 'Control.',
      fields: [
        HarborField('EN', bit: 0, description: 'Enables the device.'),
        HarborField('BANK', bit: 7, description: 'Selects the bank.'),
      ],
    ),
    HarborRegister(
      'DATA',
      offset: 0x04,
      bank: 'LOW',
      description: 'Data.',
      fields: [
        HarborField(
          'VALUE',
          bit: 0,
          width: 8,
          access: HarborAccess.ro,
          source: HarborFieldSource.live,
          hook: HarborHook.read,
          description: 'A read takes one byte.',
        ),
      ],
    ),
    HarborRegister(
      'TX',
      offset: 0x04,
      bank: 'LOW',
      description: 'Transmit.',
      fields: [
        HarborField(
          'VALUE',
          bit: 0,
          width: 8,
          access: HarborAccess.wo,
          source: HarborFieldSource.hooked,
          hook: HarborHook.write,
          description: 'A write sends one byte.',
        ),
      ],
    ),
    HarborRegister(
      'DIV',
      offset: 0x04,
      bank: 'HIGH',
      description: 'Divisor.',
      fields: [
        HarborField(
          'VALUE',
          bit: 0,
          width: 16,
          reset: 1,
          description: 'Clock divisor.',
        ),
      ],
    ),
    HarborRegister(
      'PRIO',
      offset: 0x100,
      count: 4,
      stride: 4,
      description: 'Priority.',
      fields: [
        HarborField(
          'LEVEL',
          bit: 0,
          width: 3,
          description: 'Priority level.',
          values: [HarborFieldValue('OFF', 0, 'The source cannot interrupt.')],
        ),
      ],
    ),
    HarborRegister(
      'TIME',
      offset: 0x200,
      width: 64,
      description: 'Timer.',
      fields: [
        HarborField(
          'VALUE',
          bit: 0,
          width: 64,
          reset: -1,
          access: HarborAccess.ro,
          source: HarborFieldSource.live,
          description: 'Timer count.',
        ),
      ],
    ),
  ],
  windows: [
    HarborRegisterWindow(
      'PAGE',
      offset: 0x400,
      size: 0x100,
      description: 'Page buffer.',
    ),
  ],
);

HarborRegisterMap _one(HarborRegister r, {int size = 0x1000}) =>
    HarborRegisterMap(
      name: 'one',
      description: 'One register.',
      size: size,
      registers: [r],
    );

List<String> _issues(HarborRegisterMap m) =>
    m.check().map((i) => i.toString()).toList();

void main() {
  test('a good map has no issues', () => expect(_issues(_ok), isEmpty));

  test('lookups and sizes', () {
    expect(_ok.span, 0x500);
    expect(_ok.widthOf(_ok.register('TIME')), 64);
    expect(_ok.bytesOf(_ok.register('CTRL')), 4);
    expect(_ok.keyOf(_ok.register('PRIO'), 2), 'PRIO[2]');
    expect(_ok.register('PRIO').offsetOf(3), 0x10c);
    final r = _ok.resolve('PRIO[2].LEVEL');
    expect((r.register.name, r.field.name, r.index), ('PRIO', 'LEVEL', 2));
    expect(_ok.resetOf(_ok.register('TIME')), (BigInt.one << 64) - BigInt.one);
    expect(_ok.resetOf(_ok.register('DIV')), BigInt.one);
    expect(_ok.maskOf(_ok.register('CTRL'), (f) => true), BigInt.from(0x81));
    expect(() => _ok.register('NOPE'), throwsArgumentError);
    expect(() => _ok.resolve('CTRL.NOPE'), throwsArgumentError);
    expect(HarborAccess.rc.label, 'ro, rc');
    expect(HarborAccess.w1c.svdModifiedWriteValues, 'oneToClear');
    expect(HarborAccess.rc.writable, isFalse);
    expect(HarborAccess.wo.readable, isFalse);
  });

  test('field overlap and a field outside its word', () {
    final m = _one(
      const HarborRegister(
        'R',
        offset: 0,
        description: 'R.',
        fields: [
          HarborField('A', bit: 0, width: 4, description: 'A.'),
          HarborField('B', bit: 3, width: 2, description: 'B.'),
          HarborField('C', bit: 30, width: 4, description: 'C.'),
        ],
      ),
    );
    expect(
      _issues(m),
      containsAll([
        'one.R.B: overlaps field A',
        'one.R.C: bits 33:30 are outside the 32-bit register',
      ]),
    );
  });

  test('reset too wide', () {
    final m = _one(
      const HarborRegister(
        'R',
        offset: 0,
        description: 'R.',
        fields: [
          HarborField('A', bit: 0, width: 2, reset: 4, description: 'A.'),
        ],
      ),
    );
    expect(_issues(m), ['one.R.A: reset 0x4 does not fit in 2 bits']);
  });

  test('live with write access and no hook', () {
    final m = _one(
      const HarborRegister(
        'R',
        offset: 0,
        description: 'R.',
        fields: [
          HarborField(
            'A',
            bit: 0,
            source: HarborFieldSource.live,
            description: 'A.',
          ),
          HarborField(
            'B',
            bit: 1,
            access: HarborAccess.rc,
            source: HarborFieldSource.live,
            description: 'B.',
          ),
          HarborField(
            'C',
            bit: 2,
            source: HarborFieldSource.hooked,
            description: 'C.',
          ),
          HarborField('D', bit: 3, hook: HarborHook.write, description: 'D.'),
        ],
      ),
    );
    expect(_issues(m), [
      'one.R.A: live field with write access needs a write hook',
      'one.R.B: live field with a read side effect needs a read hook',
      'one.R.C: hooked field has no hook',
      'one.R.D: storage field has a hook, use the hooked source',
    ]);
  });

  test('two registers at one offset in one bank', () {
    const a = HarborRegister(
      'A',
      offset: 0,
      description: 'A.',
      fields: [HarborField('X', bit: 0, description: 'X.')],
    );
    const b = HarborRegister(
      'B',
      offset: 0,
      description: 'B.',
      fields: [HarborField('X', bit: 0, description: 'X.')],
    );
    const m = HarborRegisterMap(
      name: 'two',
      description: 'Two.',
      size: 0x100,
      registers: [a, b],
    );
    expect(_issues(m), ['two.B: shares bytes with A in one bank']);
  });

  test('register past the device size and misaligned', () {
    final m = _one(
      const HarborRegister(
        'R',
        offset: 0x102,
        description: 'R.',
        fields: [HarborField('A', bit: 0, description: 'A.')],
      ),
      size: 0x100,
    );
    expect(
      _issues(m),
      containsAll([
        'one.R: offset 0x102 is not aligned to its 4 bytes',
        'one.R: ends at 0x106, past the device size 0x100',
      ]),
    );
  });

  test('empty descriptions', () {
    const m = HarborRegisterMap(
      name: 'e',
      description: '',
      size: 0x100,
      registers: [
        HarborRegister(
          'R',
          offset: 0,
          description: '',
          fields: [HarborField('A', bit: 0, description: '')],
        ),
      ],
    );
    expect(_issues(m), [
      'e: empty description',
      'e.R: empty description',
      'e.R.A: empty description',
    ]);
  });

  test('banks, windows and names', () {
    const m = HarborRegisterMap(
      name: 'b',
      description: 'B.',
      size: 0x100,
      banks: [
        HarborRegisterBank('X', select: 'R.NONE', value: 0, description: 'X.'),
      ],
      windows: [
        HarborRegisterWindow('W', offset: 0x00, size: 0x200, description: 'W.'),
      ],
      registers: [
        HarborRegister(
          'R',
          offset: 0,
          bank: 'Y',
          description: 'R.',
          fields: [HarborField('a', bit: 0, description: 'A.')],
        ),
      ],
    );
    expect(
      _issues(m),
      containsAll([
        'b.X: select R.NONE names no field',
        'b.R: bank Y does not exist',
        'b.R.a: name is not [A-Z][A-Z0-9_]*',
        'b.W: ends at 0x200, past the device size 0x100',
        'b.W: overlaps register R',
      ]),
    );
  });

  test('windows with a repeated name, an overlap or a register name', () {
    const m = HarborRegisterMap(
      name: 'w',
      description: 'W.',
      size: 0x100,
      windows: [
        HarborRegisterWindow('W', offset: 0x40, size: 0x20, description: 'W.'),
        HarborRegisterWindow('W', offset: 0x50, size: 0x20, description: 'W.'),
        HarborRegisterWindow('R', offset: 0x80, size: 0x10, description: 'R.'),
      ],
      registers: [
        HarborRegister(
          'R',
          offset: 0,
          description: 'R.',
          fields: [HarborField('A', bit: 0, description: 'A.')],
        ),
      ],
    );
    expect(
      _issues(m),
      containsAll([
        'w.W: name is used twice',
        'w.W: overlaps window W',
        'w.R: name is also a register name',
      ]),
    );
  });

  HarborRegisterMap oneField(HarborField f) =>
      _one(HarborRegister('R', offset: 0, description: 'R.', fields: [f]));

  test('reset is two complement over the field width', () {
    const ok = HarborField('A', bit: 0, width: 8, reset: -1, description: 'A.');
    expect(_issues(oneField(ok)), isEmpty);
    expect(ok.resetBits, BigInt.from(0xFF));
    const low = HarborField(
      'A',
      bit: 0,
      width: 8,
      reset: -128,
      description: 'A.',
    );
    expect(_issues(oneField(low)), isEmpty);
    expect(
      _issues(
        oneField(
          const HarborField(
            'A',
            bit: 0,
            width: 8,
            reset: -129,
            description: 'A.',
          ),
        ),
      ),
      ['one.R.A: reset -0x81 does not fit in 8 bits'],
    );
    expect(
      _issues(
        oneField(
          const HarborField(
            'A',
            bit: 0,
            width: 8,
            reset: 256,
            description: 'A.',
          ),
        ),
      ),
      ['one.R.A: reset 0x100 does not fit in 8 bits'],
    );
  });

  test('a field of width 0 or a negative bit gives an issue and no throw', () {
    expect(
      _issues(
        oneField(
          const HarborField(
            'A',
            bit: 0,
            width: 0,
            reset: 5,
            description: 'A.',
            values: [HarborFieldValue('V', 9, 'V.')],
          ),
        ),
      ),
      ['one.R.A: width 0 is less than 1'],
    );
    expect(
      _issues(oneField(const HarborField('A', bit: -1, description: 'A.'))),
      ['one.R.A: bit -1 is negative'],
    );
  });

  test('bank select with an index past the array', () {
    const m = HarborRegisterMap(
      name: 'b',
      description: 'B.',
      size: 0x100,
      banks: [
        HarborRegisterBank('X', select: 'R[9].F', value: 0, description: 'X.'),
      ],
      registers: [
        HarborRegister(
          'R',
          offset: 0,
          count: 2,
          stride: 4,
          description: 'R.',
          fields: [HarborField('F', bit: 0, description: 'F.')],
        ),
      ],
    );
    expect(_issues(m), ['b.X: index 9 is out of range for R']);
  });

  test('duplicate names', () {
    const r = HarborRegister(
      'R',
      offset: 0,
      description: 'R.',
      fields: [HarborField('A', bit: 0, description: 'A.')],
    );
    const r2 = HarborRegister(
      'R',
      offset: 4,
      description: 'R.',
      fields: [HarborField('A', bit: 0, description: 'A.')],
    );
    expect(
      _issues(
        const HarborRegisterMap(
          name: 'd',
          description: 'D.',
          size: 0x100,
          registers: [r, r2],
        ),
      ),
      ['d.R: name is used twice'],
    );
    expect(
      _issues(
        _one(
          const HarborRegister(
            'R',
            offset: 0,
            description: 'R.',
            fields: [
              HarborField('A', bit: 0, description: 'A.'),
              HarborField('A', bit: 1, description: 'A.'),
            ],
          ),
        ),
      ),
      ['one.R.A: name is used twice'],
    );
    expect(
      _issues(
        const HarborRegisterMap(
          name: 'd',
          description: 'D.',
          size: 0x100,
          banks: [
            HarborRegisterBank('X', select: 'R.A', value: 0, description: 'X.'),
            HarborRegisterBank('X', select: 'R.A', value: 1, description: 'X.'),
          ],
          registers: [r],
        ),
      ),
      ['d.X: name is used twice'],
    );
    expect(
      _issues(
        oneField(
          const HarborField(
            'A',
            bit: 0,
            description: 'A.',
            values: [
              HarborFieldValue('V', 0, 'V.'),
              HarborFieldValue('V', 1, 'V.'),
            ],
          ),
        ),
      ),
      ['one.R.A: value V is used twice'],
    );
  });

  test('enum values', () {
    expect(
      _issues(
        oneField(
          const HarborField(
            'A',
            bit: 0,
            description: 'A.',
            values: [HarborFieldValue('V', 2, 'V.')],
          ),
        ),
      ),
      ['one.R.A: value V does not fit in 1 bits'],
    );
    expect(
      _issues(
        oneField(
          const HarborField(
            'A',
            bit: 0,
            description: 'A.',
            values: [HarborFieldValue('V', 1, '')],
          ),
        ),
      ),
      ['one.R.A: value V has an empty description'],
    );
  });

  test('size, word width, register width, count, stride and fields', () {
    const f = [HarborField('A', bit: 0, description: 'A.')];
    HarborRegisterMap m({
      int size = 0x100,
      int wordWidth = 32,
      int? width,
      int count = 1,
      int stride = 0,
      List<HarborField> fields = f,
    }) => HarborRegisterMap(
      name: 'one',
      description: 'One.',
      size: size,
      wordWidth: wordWidth,
      registers: [
        HarborRegister(
          'R',
          offset: 0,
          width: width,
          count: count,
          stride: stride,
          description: 'R.',
          fields: fields,
        ),
      ],
    );
    expect(_issues(m(size: 0x30)), ['one: size 0x30 is not a power of two']);
    expect(_issues(m(wordWidth: 16)), ['one: word width 16 is not 32 or 64']);
    expect(_issues(m(width: 12)), ['one.R: width 12 is not 8, 16, 32 or 64']);
    expect(_issues(m(count: 0)), ['one.R: count 0 is less than 1']);
    expect(_issues(m(count: 2, stride: 2)), [
      'one.R: stride 0x2 does not hold 4 bytes',
    ]);
    expect(_issues(m(fields: const [])), ['one.R: has no fields']);
  });
}
