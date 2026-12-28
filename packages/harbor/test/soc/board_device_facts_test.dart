import 'package:harbor/harbor.dart';
import 'package:test/test.dart';

void main() {
  test('kc705 sd card detect pin has a pull-up', () {
    expect(
      HarborBoard.get('kc705').pins['sd_cd'],
      'AA21 LVCMOS25 PULLTYPE=PULLUP',
    );
  });
}
