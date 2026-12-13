import 'package:washup/core/services/session_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geocoding/geocoding.dart';

void main() {
  test('district then street, Arabic comma in Arabic', () {
    final marks = [Placemark(subLocality: 'المعادي', locality: 'القاهرة', thoroughfare: 'شارع 9')];
    expect(SessionService.addressOf(marks, ar: true), 'المعادي، شارع 9');
    expect(SessionService.addressOf(marks, ar: false), 'المعادي, شارع 9');
  });

  test('plus codes and unnamed roads are skipped for the next name', () {
    final marks = [
      Placemark(subLocality: '', locality: 'Nasr City', thoroughfare: 'Unnamed Road', street: '8GX5+2C'),
      Placemark(thoroughfare: 'Abbas El Akkad'),
    ];
    expect(SessionService.addressOf(marks, ar: false), 'Nasr City, Abbas El Akkad');
  });

  test('no readable name gives no address', () {
    expect(SessionService.addressOf([Placemark(street: '8GX5+2C')], ar: false), isNull);
  });
}
