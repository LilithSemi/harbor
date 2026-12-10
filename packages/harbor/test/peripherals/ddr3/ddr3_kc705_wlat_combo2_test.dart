@Tags(['slow'])
library;

import 'package:test/test.dart';

import 'ddr3_kc705_wlat_bench.dart';
import 'ddr3_waist_driver.dart';

void main() {
  tearDown(() async => endAndReset());

  test(
    'fly-by check and streamed stress pass, lane one tCK late, '
    'two rank build, one rank fitted',
    () => wlatComboCheck('kc705_wlat_combo2', twoRankBuild: true),
    timeout: const Timeout(Duration(minutes: 45)),
  );
}
