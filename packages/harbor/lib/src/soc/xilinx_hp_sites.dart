/// The balls of the High Performance (HP) banks of Xilinx parts, by device and
/// package. An HP bank has no IN_TERM and takes DCI on its SSTL pins. A bank
/// is HP when its IO tiles are `LIOB18` or `RIOB18` in the Project X-Ray
/// `package_pins.csv` of the part.
///
/// A device and package with no entry here have no table, and a Vivado build
/// then refuses IN_TERM on any pin.
const _hpSites = <String, String>{
  // Every bank of an Artix-7 is HR.
  'xc7a200t/sbg484': '',
  'xc7k325t/ffg900':
      'AA10 AA11 AA12 AA13 AA15 AA16 AA17 AA18 AA8 AB10 AB12 AB13 AB14 AB15 '
      'AB17 AB18 AB19 AB7 AB8 AB9 AC1 AC10 AC11 AC12 AC14 AC15 AC16 AC17 '
      'AC19 AC2 AC4 AC5 AC6 AC7 AC9 AD1 AD11 AD12 AD13 AD14 AD16 AD17 AD18 '
      'AD19 AD2 AD3 AD4 AD6 AD7 AD8 AD9 AE1 AE10 AE11 AE13 AE14 AE15 AE16 '
      'AE18 AE19 AE3 AE4 AE5 AE6 AE8 AE9 AF1 AF10 AF11 AF12 AF13 AF15 AF16 '
      'AF17 AF18 AF2 AF3 AF5 AF6 AF7 AF8 AG10 AG12 AG13 AG14 AG15 AG17 AG18 '
      'AG19 AG2 AG3 AG4 AG5 AG7 AG8 AG9 AH1 AH10 AH11 AH12 AH14 AH15 AH16 '
      'AH17 AH19 AH2 AH4 AH5 AH6 AH7 AH9 AJ1 AJ11 AJ12 AJ13 AJ14 AJ16 AJ17 '
      'AJ18 AJ19 AJ2 AJ3 AJ4 AJ6 AJ7 AJ8 AJ9 AK1 AK10 AK11 AK13 AK14 AK15 '
      'AK16 AK18 AK19 AK3 AK4 AK5 AK6 AK8 AK9 Y10 Y11 Y13 Y14 Y15 Y16 Y18 Y19',
};

/// The HP balls of [device] in [package], or null when there is no table.
Set<String>? harborXilinxHpSites(String device, String package) {
  final sites = _hpSites['$device/$package'];
  if (sites == null) return null;
  return sites.isEmpty ? <String>{} : sites.split(' ').toSet();
}
