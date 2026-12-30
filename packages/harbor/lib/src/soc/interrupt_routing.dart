import 'package:rohd/rohd.dart';
import 'package:rohd_bridge/rohd_bridge.dart';

import '../peripherals/aplic.dart';
import '../peripherals/imsic.dart';
import '../peripherals/plic.dart';
import 'harbor_soc.dart';

/// Describes the interrupt controller topology for a SoC.
///
/// Supports three configurations:
/// - **PLIC only**: Legacy, used for simpler SoCs
/// - **APLIC + IMSIC**: AIA (Advanced Interrupt Architecture), required for RVA23
/// - **APLIC in MSI mode**: APLIC converts wired interrupts to MSIs for IMSIC
///
/// ```dart
/// final routing = HarborInterruptRouting.aia(
///   aplic: aplic,
///   imsic: imsic,
/// );
///
/// // Wire all peripherals' interrupts
/// for (final peripheral in soc.peripherals) {
///   routing.connectSource(peripheral);
/// }
///
/// // Get per-hart interrupt outputs
/// final hart0Eip = routing.hartInterrupt(0);
/// ```
class HarborInterruptRouting {
  /// The PLIC instance (if using legacy interrupt delivery).
  final HarborPlic? plic;

  /// The APLIC instance (if using AIA).
  final HarborAplic? aplic;

  /// The IMSIC of all harts (if using AIA with MSI delivery).
  final HarborImsic? imsic;

  /// Number of harts.
  final int numHarts;

  /// Interrupt sources connected so far.
  int _nextSourceIndex = 1; // source 0 is reserved in PLIC/APLIC

  /// Legacy PLIC-only interrupt routing.
  HarborInterruptRouting.plic({required HarborPlic this.plic})
    : aplic = null,
      imsic = null,
      numHarts = plic.contexts;

  /// AIA interrupt routing (APLIC with wired delivery).
  HarborInterruptRouting.aplicWired({required HarborAplic this.aplic})
    : plic = null,
      imsic = null,
      numHarts = aplic.harts;

  /// AIA interrupt routing (APLIC + IMSIC with MSI delivery).
  ///
  /// This is the recommended configuration for RVA23 SoCs.
  /// APLIC converts wired interrupts from peripherals into MSIs
  /// delivered to the IMSIC files of each hart. The APLIC must be in MSI
  /// mode, have the same hart count as the IMSIC, and send each MSI to the
  /// IMSIC file of its hart. Add the APLIC MSI master with [addMsiMaster].
  HarborInterruptRouting.aia({
    required HarborAplic this.aplic,
    required HarborImsic this.imsic,
  }) : plic = null,
       numHarts = _checkAia(aplic, imsic);

  static int _checkAia(HarborAplic aplic, HarborImsic imsic) {
    if (aplic.harts != imsic.harts) {
      throw ArgumentError.value(
        imsic.harts,
        'imsic',
        'has ${imsic.harts} harts, but the APLIC has ${aplic.harts}',
      );
    }
    final msi = aplic.msi;
    if (aplic.delivery != HarborAplicDelivery.msi || msi == null) {
      throw ArgumentError.value(
        aplic.delivery,
        'aplic',
        'must be in MSI delivery mode for AIA routing',
      );
    }
    final why = msi.mismatch(imsic, aplic.harts);
    if (why != null) {
      throw ArgumentError.value(msi, 'aplic', why);
    }
    return imsic.harts;
  }

  /// Adds the MSI master of the APLIC to [soc] on its own channel. The
  /// channel reaches only the IMSIC files of the APLIC domains, so a write to
  /// another address is a counted bus error. The `msi_error_count` output
  /// becomes the SoC status port `<aplic>_msi_error_count`.
  void addMsiMaster(HarborSoC soc, {String? clockDomainName}) {
    final a = aplic;
    final i = imsic;
    final msi = a?.msi;
    if (a == null || i == null || msi == null) {
      throw StateError('addMsiMaster needs AIA routing');
    }
    soc.addMaster(
      a,
      busInterfaceName: 'msi',
      clockDomainName: clockDomainName,
      channel: '${a.name}_msi',
      targetRanges: [i.mRange!, if (msi.hasSupervisor) i.sRange],
      reachTargetsOnly: true,
    );
    soc.exposeStatus(a, 'msi_error_count');
  }

  /// Map of peripheral name to assigned source index.
  final Map<String, int> _sourceMap = {};

  /// Assigns the next available interrupt source index to a peripheral.
  ///
  /// The peripheral must have an output port named `'interrupt'`.
  /// Returns the assigned source index.
  ///
  /// Actual signal wiring should be done at the SoC level using
  /// `connectPorts` after all sources are assigned:
  /// ```dart
  /// final sourceMap = routing.connectSources(soc.peripherals);
  /// for (final entry in sourceMap.entries) {
  ///   soc.connectPorts(
  ///     peripheral.port('interrupt'),
  ///     plic.port('src_irq_${entry.value}'),
  ///   );
  /// }
  /// ```
  int connectSource(BridgeModule peripheral) {
    final sourceIdx = _nextSourceIndex++;
    final maxSources = plic?.sources ?? aplic?.sources ?? 0;

    if (sourceIdx >= maxSources) {
      throw StateError(
        'Interrupt source overflow: trying to connect source $sourceIdx '
        'but controller only has $maxSources sources',
      );
    }

    _sourceMap[peripheral.name] = sourceIdx;
    return sourceIdx;
  }

  /// Assigns interrupt source indices for multiple peripherals.
  ///
  /// Skips interrupt controllers (PLIC, APLIC, IMSIC) and peripherals
  /// that don't have an `'interrupt'` output port.
  ///
  /// Returns a map of peripheral name to assigned source index.
  Map<String, int> connectSources(List<BridgeModule> peripherals) {
    final result = <String, int>{};
    for (final p in peripherals) {
      // Skip interrupt controllers themselves
      if (p is HarborPlic || p is HarborAplic || p is HarborImsic) continue;
      // Check if peripheral has an interrupt output
      try {
        p.output('interrupt');
      } on Exception {
        continue;
      }
      result[p.name] = connectSource(p);
    }
    return result;
  }

  /// Returns the source index assigned to a peripheral, or null.
  int? sourceIndexOf(String peripheralName) => _sourceMap[peripheralName];

  /// Returns the external interrupt output for hart [index].
  ///
  /// For PLIC: returns `ext_irq_<index>`
  /// For APLIC (wired): returns bit [index] of `seip`. It throws a
  /// [StateError] when the APLIC has no supervisor domain, because no APLIC
  /// line then goes to SEIP. Use [hartMachineInterrupt] for MEIP.
  /// For APLIC+IMSIC: returns IMSIC's `seip` (supervisor external interrupt)
  Logic hartInterrupt(int index) {
    if (index >= numHarts) {
      throw RangeError('Hart index $index out of range (0-${numHarts - 1})');
    }

    if (imsic != null) {
      return imsic!.seip[index];
    } else if (plic != null) {
      return plic!.externalInterrupt[index];
    } else if (aplic != null) {
      final a = aplic!;
      if (a.externalInterrupt.isEmpty) {
        throw StateError(
          '${a.name} has no supervisor domain, so it drives no SEIP. Use '
          'hartMachineInterrupt for its MEIP lines',
        );
      }
      return a.externalInterrupt[index];
    }

    throw StateError('No interrupt controller configured');
  }

  /// Returns the machine-level external interrupt for hart [index].
  ///
  /// Only available with an IMSIC that has machine level, or with an APLIC
  /// in direct mode.
  Logic? hartMachineInterrupt(int index) {
    if (index >= numHarts) return null;
    if (imsic != null) return imsic!.meip?[index];
    return aplic?.meip?[index];
  }

  /// Total number of interrupt sources connected.
  int get sourceCount => _nextSourceIndex;

  /// Builds the routing for the interrupt controller [soc] contains.
  ///
  /// Returns null when the SoC has no PLIC and no APLIC. An APLIC in MSI mode
  /// needs an IMSIC in the SoC and gives AIA routing. A SoC with more than
  /// one IMSIC is an error.
  static HarborInterruptRouting? forSoC(HarborSoC soc) {
    for (final p in soc.peripherals) {
      if (p is HarborPlic) return HarborInterruptRouting.plic(plic: p);
    }
    final imsics = soc.peripherals.whereType<HarborImsic>().toList();
    if (imsics.length > 1) {
      throw StateError(
        '${soc.name} has ${imsics.length} IMSICs, the routing takes one',
      );
    }
    for (final p in soc.peripherals) {
      if (p is! HarborAplic) continue;
      if (p.delivery == HarborAplicDelivery.direct) {
        return HarborInterruptRouting.aplicWired(aplic: p);
      }
      if (imsics.isEmpty) {
        throw StateError('${p.name} is in MSI mode, but the SoC has no IMSIC');
      }
      return HarborInterruptRouting.aia(aplic: p, imsic: imsics.single);
    }
    return null;
  }

  /// Drives the interrupt controller source inputs from [soc]'s own numbering.
  ///
  /// [HarborSoC.interruptLineAssignments] is the ONE place a source number is
  /// chosen. The device tree, the ACPI tables and the SVD read that same map,
  /// so the wires and the tables cannot disagree.
  ///
  /// Each peripheral with an `interrupt` output drives `src_irq_<n>` of the
  /// controller, where `n` is its assigned number. A module of
  /// [HarborSoC.addInterruptLines] drives one source for each line. Every other
  /// source input is tied low. Source 0 is always tied low because RISC-V
  /// reserves it: the allocator starts at [HarborSoC.interruptBase], which is 1.
  ///
  /// Returns the assignment map that was wired.
  Map<BridgeModule, int> connectSoCSources(HarborSoC soc) {
    final lines = soc.interruptLineAssignments();
    final assignments = {for (final e in lines.entries) e.key: e.value.first};
    final controller = _controller;
    final maxSources = plic?.sources ?? aplic?.sources ?? 0;

    final driven = <int, (BridgeModule, int)>{};
    for (final entry in lines.entries) {
      for (final (line, index) in entry.value.indexed) {
        if (index < 1) {
          throw StateError(
            'Interrupt source $index for ${entry.key.name} is not legal: '
            'RISC-V reserves source 0',
          );
        }
        if (index >= maxSources) {
          throw StateError(
            'Interrupt source overflow: ${entry.key.name} needs source '
            '$index but the controller has only $maxSources sources',
          );
        }
        driven[index] = (entry.key, line);
      }
      _sourceMap[entry.key.name] = entry.value.first;
    }
    if (driven.isNotEmpty) {
      _nextSourceIndex = driven.keys.reduce((a, b) => a > b ? a : b) + 1;
    }

    for (var i = 0; i < maxSources; i++) {
      final source = driven[i];
      controller.input('src_irq_$i').srcConnection! <=
          (source == null
              ? Const(0)
              : soc.interruptSignal(
                  source.$1,
                  source.$2,
                  controller: controller,
                ));
    }
    return assignments;
  }

  /// The interrupt controller that takes the wired source inputs.
  BridgeModule get _controller {
    final c = plic ?? aplic;
    if (c == null) {
      throw StateError('No wired interrupt controller configured');
    }
    return c;
  }
}
