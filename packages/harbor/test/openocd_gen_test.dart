import 'package:harbor/harbor.dart';
import 'package:test/test.dart';

void main() {
  test('Xilinx openXC7 target emits an FTDI + BSCAN-tunnel openocd config', () {
    const t = HarborFpgaTarget.spartan7(
      device: 'xc7s50',
      package: 'csga324',
      useOpenXc7: true,
    );
    final cfg = t.generateOpenocdConfig(innerIrWidth: 5, dmIdcode: 0x10000001);
    expect(cfg, contains('adapter driver ftdi'));
    expect(
      cfg,
      contains(
        r'jtag newtap $_CHIPNAME tap -irlen 6 -expected-id 0x0362f093 -ignore-version',
      ),
    );
    expect(cfg, isNot(contains('irscan')));
    expect(cfg, contains('riscv use_bscan_tunnel 5 0'));
    expect(
      cfg,
      contains(
        r'target create $_TARGETNAME riscv -chain-position $_CHIPNAME.tap',
      ),
    );
    expect(cfg, contains('riscv set_mem_access sysbus'));
    // The `riscv` group only registers after target create, so the tunnel
    // command must come after it.
    expect(
      cfg.indexOf('target create'),
      lessThan(cfg.indexOf('use_bscan_tunnel')),
    );
  });

  test('ECP5 target emits dirtyjtag + irlen 8 + ER1', () {
    const t = HarborFpgaTarget.ecp5(device: 'lfe5u-25f', package: 'CSFBGA285');
    final cfg = t.generateOpenocdConfig(innerIrWidth: 5);
    expect(cfg, contains('adapter driver dirtyjtag'));
    expect(cfg, contains('-irlen 8'));
    expect(cfg, isNot(contains('irscan')));
    expect(cfg, contains('-expected-id 0x41111043 -ignore-version'));
  });

  test('Cyclone IV target emits a USB-Blaster config tunneled on USER1', () {
    const t = HarborFpgaTarget.cyclone4e();
    final cfg = t.generateOpenocdConfig(
      innerIrWidth: 5,
      adapterSerial: '91d28408',
    );
    expect(
      cfg,
      contains(
        'adapter driver usb_blaster\n'
        'usb_blaster lowlevel_driver ftdi\n'
        'transport select jtag\n',
      ),
    );
    expect(cfg, isNot(contains('adapter speed')));
    expect(cfg, isNot(contains('adapter serial')));
    expect(cfg, isNot(contains('vid_pid')));
    expect(cfg, contains('set _CHIPNAME ep4ce40'));
    expect(
      cfg,
      contains(
        r'jtag newtap $_CHIPNAME tap -irlen 10 -expected-id 0x020f40dd -ignore-version',
      ),
    );
    expect(cfg, isNot(contains('irscan')));
    expect(
      cfg,
      contains(
        'riscv set_bscan_tunnel_ir 0x00e\n'
        'riscv use_bscan_tunnel 5 0\n',
      ),
    );
    expect(
      cfg.indexOf('target create'),
      lessThan(cfg.indexOf('set_bscan_tunnel_ir')),
    );
  });

  test('the other targets keep their config without a tunnel IR or serial', () {
    const t = HarborFpgaTarget.ecp5(device: 'lfe5u-25f', package: 'CSFBGA285');
    final cfg = t.generateOpenocdConfig(innerIrWidth: 5);
    expect(cfg, isNot(contains('set_bscan_tunnel_ir')));
    expect(cfg, isNot(contains('adapter serial')));
  });

  test('KC705 pins the xc7k325t id and the adapter serial', () {
    const t = HarborFpgaTarget.kintex7(
      device: 'xc7k325t',
      package: 'ffg900',
      useOpenXc7: true,
    );
    final withSerial = t.generateOpenocdConfig(
      innerIrWidth: 5,
      adapterSerial: '210203AF54AC',
    );
    expect(withSerial, contains('-expected-id 0x03651093 -ignore-version'));
    expect(withSerial, contains('adapter serial 210203AF54AC\n'));
    expect(withSerial, isNot(contains('irscan')));
    expect(withSerial, isNot(contains('_USER')));
    final without = t.generateOpenocdConfig(innerIrWidth: 5);
    expect(without, isNot(contains('adapter serial')));
  });

  test(
    'the Nexys Video config uses FTDI channel B, other boards channel A',
    () {
      String cfgOf(String board) => HarborBoard.get(
        board,
      ).fpgaTarget().generateOpenocdConfig(innerIrWidth: 5);
      final nexys = cfgOf('nexys-video');
      expect(nexys, contains('ftdi channel 1\n'));
      expect(nexys, contains('ftdi layout_init 0x00e8 0x00eb\n'));
      for (final board in ['arty-s7-50', 'kc705', 'ax7203']) {
        final cfg = cfgOf(board);
        expect(cfg, contains('ftdi channel 0\n'), reason: board);
        expect(
          cfg,
          contains('ftdi layout_init 0x0088 0x008b\n'),
          reason: board,
        );
      }
    },
  );
}
