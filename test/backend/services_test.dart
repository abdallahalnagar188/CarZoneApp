// The app's own services on the backend: what they send, and the errors the screens get.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:http/http.dart' as http;
import 'package:washup/commons/models/vehicle_model.dart';
import 'package:washup/core/backend/backend.dart';
import 'package:washup/core/network/api_call.dart';
import 'package:washup/core/services/order_service.dart';
import 'package:washup/core/services/washup_db_service.dart';
import 'package:washup/features/auth/data/repo/auth_repo.dart';

import '../qa/qa_helpers.dart';
import 'support.dart';

void main() {
  late WashUpDbService db;
  late List<Object> replies;
  late FakeServer server;

  final order = {
    'id': 'or_1', 'number': 'WU-1', 'code': '1234', 'status': 'pending', 'customer_id': 'cu_1', 'branch_id': 'br_1',
    'subtotal': 100, 'discount': 0, 'total': 100, 'duration_min': 30,
    'scheduled_at': '2026-12-30T10:00:00Z', 'created_at': '2026-12-24T10:00:00Z', 'order_items': [], 'order_events': [],
  };

  http.Response next(http.Request r) {
    final reply = replies.removeAt(0);
    return reply is http.Response ? reply : throw reply;
  }

  setUp(() async {
    db = freshDb();
    replies = [];
    server = FakeServer({
      'POST /customer/orders': next,
      'POST /customer/orders/or_1/cancel': (_) => ok({...order, 'status': 'cancelled', 'late_cancel': true}),
      'POST /customer/vehicles': next,
      'PATCH /customer/vehicles/ve_server': (_) => ok({}),
      'DELETE /customer/me': next,
      'POST /customer/me/phone': next,
      'POST /customer/auth/otp': next,
      'POST /customer/auth/otp/verify': next,
      'PATCH /customer/me': (_) => ok({'id': 'cu_1', 'user_id': 'account-1', 'name': 'Mona', 'phone': null, 'locale': 'ar', 'status': 'active'}),
    });
    await startBackend(server, storage: MemoryStorage(switched: true, session: saved('old')));
  });
  tearDown(() {
    Backend.reset();
    Get.reset();
  });

  final slot = DateTime.utc(2026, 12, 30, 10);
  Future<void> book({DateTime? at}) =>
      OrderService().create(branchId: 'br_1', primaryId: 'sv_1', addonIds: const [], vehicleId: 've_1', slot: at ?? slot);
  List<String?> keys() => server.to('/customer/orders').map((r) => r.headers['Idempotency-Key']).toList();

  test('the same booking after a lost answer keeps its key; a new or changed one gets its own', () async {
    replies = [http.ClientException('lost'), http.Response('bad gateway', 502), ok(order), ok(order)];
    await expectLater(book(), throwsA(isA<ApiException>()));
    await expectLater(book(), throwsA(isA<ApiException>()));
    await book();
    await book();
    expect(keys().take(3).toSet(), hasLength(1));
    expect(keys()[3], isNot(keys()[2]), reason: 'the first booking was answered');

    replies = [http.ClientException('lost'), ok(order)];
    await expectLater(book(), throwsA(isA<ApiException>()));
    await book(at: slot.add(const Duration(hours: 1)));
    expect(keys()[5], isNot(keys()[4]), reason: 'another time is another booking');
  });

  test('booking again after cancelling is a new booking', () async {
    replies = [ok(order), http.ClientException('lost'), ok(order)];
    await book();
    await expectLater(book(), throwsA(isA<ApiException>()));
    await OrderService().cancel(db.order('or_1')!, 'x');
    expect(db.order('or_1')!.lateCancel, isTrue);
    await book();
    expect(keys().toSet(), hasLength(3));
  });

  test('refusals become the errors the booking screens show', () async {
    for (final (code, matcher) in [
      ('slot_too_soon', isA<SlotTooSoonException>()),
      ('slot_too_far', isA<SlotTooFarException>()),
      ('slot_outside_hours', isA<SlotOutsideHoursException>()),
      ('slot_unavailable', isA<SlotTakenException>()),
      ('vehicle_busy', isA<BookingException>().having((e) => e.code, 'code', 'vehicle_busy')),
      ('ACCOUNT_SUSPENDED', isA<BookingException>().having((e) => e.code, 'code', 'account_suspended')),
    ]) {
      replies = [refused(409, code)];
      await expectLater(book(), throwsA(matcher), reason: code);
    }
  });

  test('a new car takes the id the server gave it; an edit keeps it', () async {
    final car = VehicleModel(id: 've_local', customerId: 'cu_1', make: 'Kia', model: 'Rio', color: 'red', plate: 'A 1');
    db.vehicles.add(car);
    replies = [ok({...car.toJson(), 'id': 've_server'})];
    await db.saveVehicle(car, isNew: true);
    expect(db.vehicles.single.id, 've_server');
    expect(jsonDecode(server.to('/customer/vehicles').single.body), isNot(contains('id')));
    await db.saveVehicle(db.vehicles.single);
    expect(server.to('/customer/vehicles/ve_server').single.method, 'PATCH');
  });

  test('deleting the account: refusals keep the session, success ends it', () async {
    final repo = AuthRepo();
    replies = [refused(409, 'active_booking'), refused(409, 'STAFF_ACCOUNT'), ok(null)];
    await expectLater(repo.deleteAccount(), throwsA(isA<ActiveBookingException>()));
    await expectLater(repo.deleteAccount(), throwsA(isA<StaffAccountException>()));
    expect(repo.currentAuthUser, isNotNull);
    await repo.deleteAccount();
    expect(repo.currentAuthUser, isNull);
  });

  test('codes: each refusal has its own text, and a lost connection is not a wrong code', () async {
    final repo = AuthRepo();
    replies = [
      refused(429, 'TOO_MANY_REQUESTS'), refused(422, 'COUNTRY_NOT_SERVED'), refused(503, 'PROVIDER_DOWN'),
      refused(422, 'CODE_WRONG'), refused(422, 'CODE_EXPIRED'), http.ClientException('lost'), //
    ];
    // Without translations loaded, `.tr` returns the key.
    expect(await repo.sendOtp('+201001234567'), 'login.rate_limit');
    expect(await repo.sendOtp('+201001234567'), 'login.countryNotServed');
    expect(await repo.sendOtp('+201001234567'), 'login.sms_error');
    expect(await repo.verifyOtp('+201001234567', '000000'), 'otp.invalid');
    expect(await repo.verifyOtp('+201001234567', '000000'), 'otp.expired');
    expect(repo.lastFailureWasNetwork, isFalse);
    expect(await repo.verifyOtp('+201001234567', '000000'), 'error.offline');
    expect(repo.lastFailureWasNetwork, isTrue);
    replies = [refused(409, 'PHONE_IN_USE')];
    await expectLater(repo.requestPhoneChange('+201001234567'), throwsA(isA<PhoneInUseException>()));
  });

  test('a Google or Apple customer can finish the profile without a phone', () async {
    final customer = await AuthRepo().register('account-1', '', 'Mona');
    expect((customer.id, customer.phone), ('cu_1', ''));
    expect(jsonDecode(server.to('/customer/me').single.body), {'name': 'Mona', 'locale': 'ar'});
  });
}
