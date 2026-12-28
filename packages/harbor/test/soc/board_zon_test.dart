import 'package:harbor/harbor.dart';
import 'package:rohd/rohd.dart';
import 'package:test/test.dart';

const _kc705Zon = '''
.{
    .vendor = "Lilith Semiconductor",
    .product = "Delta V1",
    .family = "kc705_soc",
    .cpu = .{ .model = "River RC1.f", .isa = "rv64imac", .harts = 2, .clock_hz = 100000000 },
    .memory = .{
        .{ .type = .ddr3, .max_size_bytes = 1073741824, .width_bits = 64, .form_factor = .sodimm },
    },
    .board = .{ .preset = "kc705", .fpga_part = "xc7k325tffg900-2" },
}
''';

const _artyZon = '''
.{
    .family = "arty_soc",
    .cpu = .{ .model = "", .isa = "rv32imac", .harts = 1 },
    .memory = .{
        .{ .type = .ddr3, .size_bytes = 268435456, .width_bits = 16, .form_factor = .chip },
    },
    .board = .{ .preset = "arty-s7-50", .fpga_part = "xc7s50csga324-1" },
}
''';

/// A DDR3 of [board]. [runtime] builds the training window, which needs a
/// hardware PHY, so that build has the PHY stand-in in place of a sim target.
HarborDdr3 _ddr(HarborDdr3Board board, {bool runtime = false}) => HarborDdr3(
  board: board,
  baseAddress: 0x80000000,
  clockHz: 100000000,
  busAddressWidth: 32,
  target: runtime ? null : const HarborSimTarget(),
  phyStandIn: runtime,
  useSpd: !runtime,
  name: 'ddr',
);

void main() {
  tearDown(Simulator.reset);

  test('KC705 with DDR3 gives every field', () {
    final soc = HarborSoC(
      name: 'kc705_soc',
      compatible: 'test,kc705',
      model: 'Delta V1',
      manufacturer: 'Lilith Semiconductor',
      board: HarborBoard.get('kc705'),
      cpus: const [
        HarborCpu(
          hartId: 0,
          isa: 'rv64imac',
          model: 'River RC1.f',
          clockFrequency: 100000000,
        ),
        HarborCpu(
          hartId: 1,
          isa: 'rv64imac',
          model: 'River RC1.f',
          clockFrequency: 100000000,
        ),
      ],
    );
    soc.addPeripheral(_ddr(HarborDdr3Board.kc705()));
    expect(soc.generateBoardZon(), _kc705Zon);
  });

  test('Arty S7 with DDR3L omits what the SoC does not know', () {
    final soc = HarborSoC(
      name: 'arty_soc',
      compatible: 'test,arty',
      board: HarborBoard.get('arty-s7-50'),
      cpus: const [HarborCpu(hartId: 0, isa: 'rv32imac')],
    );
    soc.addPeripheral(_ddr(HarborDdr3Board.artyS7()));
    expect(soc.generateBoardZon(), _artyZon);
  });

  test('a second memory on KC705 is a soldered chip', () {
    final soc = HarborSoC(
      name: 'kc705_soc',
      compatible: 'test,kc705',
      board: HarborBoard.get('kc705'),
    );
    soc.addPeripheral(_ddr(HarborDdr3Board.kc705()));
    soc.addPeripheral(
      HarborSdram(
        config: const HarborSdramConfig.as4c16m16sb6(),
        baseAddress: 0x40000000,
        clockHz: 100000000,
        target: const HarborSimTarget(),
        name: 'sdram',
      ),
    );
    final lines = soc
        .generateBoardZon()
        .split('\n')
        .where((l) => l.contains('.type ='))
        .toList();
    expect(lines, hasLength(2));
    expect(lines[0], contains('.max_size_bytes = 1073741824'));
    expect(lines[0], contains('.form_factor = .sodimm'));
    expect(lines[1], contains('.type = .sdram, .size_bytes = '));
    expect(lines[1], contains('.form_factor = .chip'));
  });

  test('a socketed runtime-train DDR3 reports the window less the reserve', () {
    final board = HarborDdr3Board.kc705(runtimeTrain: true);
    final size = board.config.size;
    final info = _ddr(board, runtime: true).memoryInfo;
    expect(info.kind, HarborMemoryKind.ddr3);
    expect(info.sizeBytes, size - HarborDdr3.trainReserve);
    expect(info.maxSizeBytes, size - HarborDdr3.trainReserve);
    expect(info.widthBits, 64);
    expect(info.formFactor, HarborMemoryFormFactor.sodimm);
  });

  test('a KC705 DDR3 is a SO-DIMM with a max size and no fixed size', () {
    final info = _ddr(HarborDdr3Board.kc705()).memoryInfo;
    expect(info.formFactor, HarborMemoryFormFactor.sodimm);
    expect(info.maxSizeBytes, 0x40000000);
    for (final ranks in [1, 2]) {
      expect(HarborDdrConfig.kc705(ranks: ranks).socketed, isTrue);
    }
    final zon = HarborBoardZonGenerator(
      family: 'f',
      memories: [info],
    ).generate();
    expect(zon, contains('.form_factor = .sodimm'));
    expect(zon, contains('.max_size_bytes = 1073741824'));
    expect(zon, isNot(contains('.size_bytes')));
  });

  test('a soldered DDR3 stays a chip with a size', () {
    final info = _ddr(HarborDdr3Board.artyS7()).memoryInfo;
    expect(info.formFactor, HarborMemoryFormFactor.chip);
    final zon = HarborBoardZonGenerator(
      family: 'f',
      memories: [info],
    ).generate();
    expect(zon, contains('.form_factor = .chip'));
    expect(zon, contains('.size_bytes = '));
    expect(zon, isNot(contains('.max_size_bytes')));
  });

  test('a socketed DDR3 with spd_info has the reserve out of its bound', () {
    final ddr = HarborDdr3(
      board: HarborDdr3Board.kc705(),
      baseAddress: 0x80000000,
      clockHz: 83333333,
      phyStandIn: true,
      name: 'ddr',
    );
    final usable = ddr.config.size - HarborDdr3.trainReserve;
    expect(ddr.usableSize, usable);
    expect(ddr.spdInfoBase, 0x80000000 + usable + HarborDdr3.trainWindowSize);
    final zon = HarborBoardZonGenerator(
      family: 'f',
      memories: [ddr.memoryInfo],
    ).generate();
    expect(zon, contains('.max_size_bytes = $usable,'));
    expect(zon, isNot(contains('.size_bytes')));
  });

  test('a SoC with no board, vendor, cpu or memory gives the family only', () {
    final soc = HarborSoC(name: 'bare', compatible: 'test,bare');
    expect(soc.generateBoardZon(), '.{\n    .family = "bare",\n}\n');
  });

  test('the soc and board names give the soc line and the board name', () {
    final soc = HarborSoC(
      name: 'kc705_soc',
      compatible: 'test,kc705',
      board: HarborBoard.get('kc705'),
      socFamily: 'Estuary',
      socVariant: 'V1',
      boardName: 'KC705',
    );
    final lines = soc.generateBoardZon().split('\n');
    const socLine = '    .soc = .{ .family = "Estuary", .variant = "V1" },';
    expect(
      lines.indexOf(socLine),
      lines.indexOf('    .family = "kc705_soc",') + 1,
    );
    expect(
      lines.where((l) => l.startsWith('    .board = ')).single,
      startsWith('    .board = .{ .name = "KC705", .preset = '),
    );
  });

  test('only the soc family gives a soc line with one field', () {
    final soc = HarborSoC(
      name: 'bare',
      compatible: 'test,bare',
      socFamily: 'Estuary',
    );
    expect(
      soc.generateBoardZon(),
      '.{\n    .family = "bare",\n    .soc = .{ .family = "Estuary" },\n}\n',
    );
  });

  test('a board name with no board gives the name only', () {
    final soc = HarborSoC(
      name: 'bare',
      compatible: 'test,bare',
      boardName: 'KC705',
    );
    expect(
      soc.generateBoardZon(),
      '.{\n    .family = "bare",\n    .board = .{ .name = "KC705" },\n}\n',
    );
  });

  test('no soc or board names leave the output as it was', () {
    final soc = HarborSoC(
      name: 'kc705_soc',
      compatible: 'test,kc705',
      board: HarborBoard.get('kc705'),
    );
    final zon = soc.generateBoardZon();
    expect(zon, isNot(contains('.soc')));
    expect(zon, isNot(contains('.name')));
  });

  test('a model with soc or board names gives no product', () {
    final soc = HarborSoC(
      name: 'kc705_soc',
      compatible: 'test,kc705',
      model: 'Estuary V1',
      board: HarborBoard.get('kc705'),
      socFamily: 'Estuary',
      socVariant: 'V1',
      boardName: 'KC705',
    );
    expect(soc.generateBoardZon(), isNot(contains('.product')));
    expect(soc.model, 'Estuary V1');
  });

  test('two memories give a tuple', () {
    const gen = HarborBoardZonGenerator(
      family: 'f',
      memories: [
        HarborMemoryInfo(
          kind: HarborMemoryKind.sdram,
          sizeBytes: 1024,
          widthBits: 16,
        ),
        HarborMemoryInfo(
          kind: HarborMemoryKind.psram,
          sizeBytes: 2048,
          widthBits: 4,
        ),
      ],
    );
    expect(gen.generate(), '''
.{
    .family = "f",
    .memory = .{
        .{ .type = .sdram, .size_bytes = 1024, .width_bits = 16, .form_factor = .chip },
        .{ .type = .other, .size_bytes = 2048, .width_bits = 4, .form_factor = .chip },
    },
}
''');
  });

  test('new memory kinds keep their own tag', () {
    for (final k in [
      HarborMemoryKind.ddr5,
      HarborMemoryKind.lpddr4,
      HarborMemoryKind.lpddr5,
    ]) {
      final z = HarborBoardZonGenerator(
        family: 'f',
        memories: [HarborMemoryInfo(kind: k, sizeBytes: 1, widthBits: 8)],
      ).generate();
      expect(z, contains('.type = .${k.name},'));
    }
  });

  test('a socketed tuple gives a window and no fitted size', () {
    const gen = HarborBoardZonGenerator(
      family: 'f',
      memories: [
        HarborMemoryInfo(
          kind: HarborMemoryKind.ddr3,
          sizeBytes: 4096,
          widthBits: 64,
          formFactor: HarborMemoryFormFactor.sodimm,
        ),
        HarborMemoryInfo(
          kind: HarborMemoryKind.ddr3,
          sizeBytes: 8192,
          maxSizeBytes: 16384,
          widthBits: 64,
          formFactor: HarborMemoryFormFactor.sodimm,
        ),
      ],
    );
    expect(gen.generate(), '''
.{
    .family = "f",
    .memory = .{
        .{ .type = .ddr3, .max_size_bytes = 4096, .width_bits = 64, .form_factor = .sodimm },
        .{ .type = .ddr3, .max_size_bytes = 16384, .width_bits = 64, .form_factor = .sodimm },
    },
}
''');
  });

  test('strings are escaped for Zig', () {
    expect(
      HarborBoardZonGenerator.quote('a"b\\c\nd\te\x01\x7f'),
      r'"a\"b\\c\nd\te\x01\x7f"',
    );
  });

  test('every field and tag is one the firmware reader allows', () {
    const top = {
      'vendor',
      'product',
      'family',
      'version',
      'sku',
      'chassis_type',
      'cpu',
      'memory',
      'board',
      'soc',
    };
    const cpu = {'model', 'isa', 'harts', 'clock_hz'};
    const mem = {
      'type',
      'form_factor',
      'width_bits',
      'size_bytes',
      'max_size_bytes',
    };
    const board = {'name', 'preset', 'fpga_part'};
    const types = {
      'other',
      'unknown',
      'dram',
      'sram',
      'sdram',
      'ddr',
      'ddr2',
      'ddr3',
      'ddr4',
      'lpddr4',
      'ddr5',
      'lpddr5',
    };
    const forms = {'other', 'unknown', 'chip', 'dimm', 'sodimm'};
    final texts = [
      _kc705Zon,
      _artyZon,
      for (final k in HarborMemoryKind.values)
        for (final f in HarborMemoryFormFactor.values)
          HarborBoardZonGenerator(
            family: 'f',
            cpus: const [HarborCpu(hartId: 0, isa: 'rv64i')],
            board: HarborBoard.get('kc705'),
            memories: [
              HarborMemoryInfo(
                kind: k,
                sizeBytes: 1,
                widthBits: 8,
                formFactor: f,
              ),
            ],
          ).generate(),
    ];
    final field = RegExp(r'\.([a-z_0-9]+) =');
    final tag = RegExp(r'= \.([a-z0-9]+)\b');
    for (final t in texts) {
      for (final line in t.split('\n')) {
        final names = field.allMatches(line).map((m) => m[1]!).toList();
        final allowed = line.contains('.type =')
            ? mem
            : line.contains('.isa =')
            ? {...cpu, 'cpu'}
            : line.contains('.preset =')
            ? {...board, 'board'}
            : top;
        expect(allowed.containsAll(names), isTrue, reason: line);
      }
      for (final m in tag.allMatches(t)) {
        expect(
          {...types, ...forms}.contains(m[1]),
          isTrue,
          reason: '${m[1]} in $t',
        );
      }
    }
  });

  test('the output has balanced braces and escaped strings', () {
    final text = HarborBoardZonGenerator(
      vendor: 'q"\\\n',
      family: 'f',
      memories: const [
        HarborMemoryInfo(
          kind: HarborMemoryKind.ddr3,
          sizeBytes: 1,
          widthBits: 8,
        ),
        HarborMemoryInfo(
          kind: HarborMemoryKind.psram,
          sizeBytes: 2,
          widthBits: 4,
        ),
      ],
    ).generate();
    for (final t in [_kc705Zon, _artyZon, text]) {
      var depth = 0;
      var inString = false;
      for (var i = 0; i < t.length; i++) {
        final c = t[i];
        if (inString) {
          if (c == '\\') {
            i++;
          } else if (c == '"') {
            inString = false;
          } else {
            expect(c, isNot('\n'), reason: 'raw newline in a string');
          }
        } else if (c == '"') {
          inString = true;
        } else if (c == '{') {
          depth++;
        } else if (c == '}') {
          depth--;
          expect(depth, greaterThanOrEqualTo(0));
        }
      }
      expect(inString, isFalse);
      expect(depth, 0);
      expect(t, startsWith('.{'));
    }
    expect(text, contains(r'.vendor = "q\"\\\n"'));
  });
}
