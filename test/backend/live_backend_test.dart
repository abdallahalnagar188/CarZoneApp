// The app's own services against a running backend with demo data, in the order a person would use them. Started by
// test/clients/server.ts of washup-backend, which also plays WhatsApp and the staff of the wash.
//
//   flutter test --tags backend --dart-define=TEST_API=http://127.0.0.1:4000 --dart-define=TEST_CONTROL=http://127.0.0.1:4310
@Tags(['backend'])
library;

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:washup/commons/models/branch_model.dart';
import 'package:washup/commons/models/order_model.dart';
import 'package:washup/commons/models/vehicle_model.dart';
import 'package:washup/commons/models/wash_service_model.dart';
import 'package:washup/core/backend/backend.dart';
import 'package:washup/core/backend/backend_storage.dart';
import 'package:washup/core/backend/release_gate.dart';
import 'package:washup/core/enums/enums.dart';
import 'package:washup/core/services/availability_service.dart';
import 'package:washup/core/services/deep_link_service.dart';
import 'package:washup/core/services/order_service.dart';
import 'package:washup/core/services/pricing_service.dart';
import 'package:washup/core/services/support_info_service.dart';
import 'package:washup/core/services/washup_db_service.dart';
import 'package:washup/features/auth/data/repo/auth_repo.dart';

import '../qa/qa_helpers.dart';
import 'support.dart';

const api = String.fromEnvironment('TEST_API');
const control = String.fromEnvironment('TEST_CONTROL', defaultValue: 'http://127.0.0.1:4310');

Future<Map<String, dynamic>> outside(String path, [Object? body]) async {
  final uri = Uri.parse('$control$path');
  final reply = path.startsWith('/code') ? await http.get(uri) : await http.post(uri, body: jsonEncode(body ?? {}));
  if (reply.statusCode != 200) throw StateError('$path: ${reply.body}');
  return jsonDecode(reply.body) as Map<String, dynamic>;
}

Future<String> codeFor(String phone) async => (await outside('/code?phone=${Uri.encodeQueryComponent(phone)}'))['code'] as String;

Future<void> until(bool Function() done, String what, {int seconds = 20}) async {
  for (var i = 0; i < seconds * 10; i++) {
    if (done()) return;
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  fail('$what did not happen in $seconds s');
}

void main() {
  if (api.isEmpty) {
    test('against a running backend', () {}, skip: 'no --dart-define=TEST_API');
    return;
  }

  final storage = MemoryStorage();
  final previous = MemoryPrevious(const PreviousLogin(refreshToken: 'saved-by-supabase', phone: '+201098765432', provider: 'phone'));
  final batch = DateTime.now().millisecondsSinceEpoch % 1000000;
  String number(int n) => '+2010$n${'$batch'.padLeft(7, '0')}';
  final repo = AuthRepo();
  late WashUpDbService db;
  late BranchModel branch;
  late WashServiceModel service;
  late OrderModel order;

  Future<void> start() => Backend.start(
        address: api, platform: 'android', version: () async => '1.1.6', storage: storage, previous: previous,
      );

  Future<DateTime> freeSlot({String? moving, int skip = 0}) async {
    for (var day = 1; day < 8; day++) {
      final date = BranchTimeHelper.cairoNow().add(Duration(days: day));
      final slots = await AvailabilityService().fetchRemoteSlots(branch, date, durationMin: service.durationMin, excludeOrderId: moving);
      if (slots.length > skip) return slots[skip].start;
    }
    fail('no free time in a week');
  }

  setUpAll(() => db = freshDb());
  tearDownAll(Backend.reset);

  test('before the change the app stays where it is', () async {
    await start();
    expect(Backend.on, isFalse);
    expect(Backend.maybe!.gate.state.value, isA<GateOpen>());
    expect(previous.login, isNotNull);
  });

  test('on the day of the change the phone moves and the customer stays signed in', () async {
    await outside('/open');
    await Backend.maybe!.check();
    expect(Backend.on, isTrue);
    expect(previous.login, isNull);
    expect(AuthRepo.hasConfirmedPhone(repo.currentAuthUser!, '+201098765432'), isTrue);
    final customer = await repo.syncProfile(phone: '+201098765432');
    expect(customer!.name, 'Mariam Before');
    await repo.signOut();
    expect(repo.currentAuthUser, isNull);
  });

  test('signing in with a code, wrong then right, and making the profile', () async {
    final phone = number(1);
    expect(await repo.sendOtp(phone), isNull);
    expect(await repo.sendOtp(phone), 'login.rate_limit', reason: 'one code a minute');
    final code = await codeFor(phone);
    expect(await repo.verifyOtp(phone, code == '111111' ? '222222' : '111111'), 'otp.invalid');
    expect(await repo.verifyOtp(phone, code), isNull);
    final user = repo.currentAuthUser!;
    expect(AuthRepo.hasConfirmedPhone(user, phone), isTrue);
    expect(await repo.findCustomerByAuthId(user.id), isNull, reason: 'no profile yet');
    final customer = await repo.register(user.id, phone, 'Omar Test');
    expect((customer.name, customer.phone), ('Omar Test', phone));
  });

  test('home, search, a wash and the contact details', () async {
    expect(await db.fetchHomeData(), isTrue, reason: db.errorMessage.value);
    expect(db.areas, isNotEmpty);
    expect(db.countries.map((c) => c.code), containsAll(['EG', 'SA', 'KW']));
    expect(db.categories, isNotEmpty);
    expect(db.branches, isNotEmpty);
    final found = await db.discover(lat: 30.0642, lng: 31.348, country: 'EG', throwOnError: true);
    expect(found, isNotEmpty);
    expect([for (final f in found) f.km], orderedEquals([for (final f in found) f.km]..sort()));
    branch = found.map((f) => f.branch).firstWhere((b) => b.bookable && db.servicesFor(b.id).any((s) => s.type == ServiceType.primary));
    branch = (await db.fetchBranchDetails(branch.id, throwOnError: true))!;
    expect(branch.hoursKnown, isTrue);
    service = db.servicesFor(branch.id).firstWhere((s) => s.type == ServiceType.primary);
    expect((await SupportInfo.load()).phone, isNotEmpty);
    final page = await http.get(Uri.parse(DeepLinkService.buildShareUrl(branch.id)));
    expect(page.statusCode, 200);
    expect(await db.fetchBranchDetails('br_nowhere', throwOnError: true), isNull);
  });

  test('cars and favorites', () async {
    final me = db.customers.last.id;
    for (final (i, plate) in ['س ص 1$batch', 'س ص 2$batch'].indexed) {
      final car = VehicleModel(id: 've_local$i', customerId: me, make: 'Kia', model: 'Rio', color: 'red', plate: plate);
      db.vehicles.add(car);
      await db.saveVehicle(car, isNew: true);
    }
    var cars = await db.fetchVehicles(me);
    expect(cars, hasLength(2));
    final second = cars.last..isDefault = true;
    second.color = 'blue';
    await db.saveVehicle(second);
    cars = await db.fetchVehicles(me);
    expect(cars.where((c) => c.isDefault).single.id, second.id);
    expect(cars.firstWhere((c) => c.id == second.id).color, 'blue');
    expect(await db.deleteVehicle(cars.firstWhere((c) => c.id != second.id).id), isTrue);
    expect(await db.fetchVehicles(me), hasLength(1));

    expect(await db.toggleFavorite(branch.id, me), isTrue);
    db.favorites.clear();
    await db.loadFavorites(me);
    expect(db.favorites, {branch.id});
    expect(await db.toggleFavorite(branch.id, me), isTrue);
  });

  test('price, booking, moving and a note', () async {
    final car = db.vehicles.single.id;
    final quote = (await PricingService().serverQuote(branchId: branch.id, primaryId: service.id))!;
    final slot = await freeSlot();
    order = await OrderService().create(branchId: branch.id, primaryId: service.id, addonIds: const [], vehicleId: car, slot: slot);
    expect(order.total, quote.total, reason: 'charged what was shown');
    expect(order.scheduledAt.isAtSameMomentAs(slot), isTrue);
    expect(order.code, isNotEmpty);

    // The same car at the same time is refused, with the error the screen explains.
    await expectLater(
      OrderService().create(branchId: branch.id, primaryId: service.id, addonIds: const [], vehicleId: car, slot: slot),
      throwsA(anyOf(isA<BookingException>(), isA<SlotTakenException>())),
    );

    final later = await freeSlot(moving: order.id, skip: 2);
    await OrderService().reschedule(order, later);
    expect(order.scheduledAt.isAtSameMomentAs(later), isTrue);
    expect(await OrderService().addNote(order.id, 'عند الباب الخلفي'), isTrue);
    await db.refreshOrder(order.id, throwOnError: true);
    expect(db.order(order.id)!.scheduledAt.isAtSameMomentAs(later), isTrue);
    final page = await db.fetchUserBookings(userId: db.customers.last.id, throwOnError: true);
    expect(page.map((o) => o.id), [order.id]);
    expect(page.single.items.single.serviceId, service.id);
  });

  test('a booking keeps the account: it cannot be deleted while one is open', () async {
    await expectLater(repo.deleteAccount(), throwsA(isA<ActiveBookingException>()));
    expect(repo.currentAuthUser, isNotNull);
  });

  test('what the wash does arrives by itself, then the visit is rated and reported', () async {
    db.subscribeToCustomerOrders(db.customers.last.id);
    await until(() => Backend.maybe!.events.connected, 'the live connection');
    final before = db.notifications.length;
    await outside('/finish?order=${order.id}');
    await until(() => db.order(order.id)!.status == OrderStatus.completed, 'the completed order');
    await until(() => db.notifications.length > before, 'the notification');

    order = db.order(order.id)!;
    await OrderService().review(order, 5, const ['clean'], 'ممتاز');
    db.reviews.clear();
    await db.fetchOrderReview(order.id);
    expect(db.reviews.singleWhere((r) => r.orderId == order.id).stars, 5);

    expect(await OrderService().report(order, 'quality', 'بقعة على الباب'), isNotEmpty);

    await db.markAllNotificationsRead(db.customers.last.id);
    expect(await db.fetchNotifications(db.customers.last.id, throwOnError: true), everyElement(predicate((dynamic n) => n.read == true)));
  });

  test('cancelling, then the same booking again', () async {
    final car = db.vehicles.single.id;
    final slot = await freeSlot(skip: 3);
    Future<OrderModel> book() =>
        OrderService().create(branchId: branch.id, primaryId: service.id, addonIds: const [], vehicleId: car, slot: slot);
    final first = await book();
    await OrderService().cancel(first, 'اختبار');
    expect(first.status, OrderStatus.cancelled);
    final second = await book();
    expect(second.id, isNot(first.id));
    await OrderService().cancel(second, 'اختبار');
  });

  test('changing the phone: a number in use is refused, a free one is confirmed by its code', () async {
    await expectLater(repo.requestPhoneChange('+201098765432'), throwsA(isA<PhoneInUseException>()));
    final phone = number(2);
    expect(await repo.requestPhoneChange(phone), isNull);
    expect(await repo.verifyPhoneChange(phone, await codeFor(phone)), isNull);
    expect((await repo.syncProfile(phone: phone))!.phone, phone);
    await db.updateCustomerProfile(db.customers.last.id, {'notify_offers': false});
  });

  test('the next start is still signed in, and an ended access token is renewed', () async {
    final saved = jsonDecode(storage.session!) as Map<String, dynamic>;
    storage.session = jsonEncode({...saved, 'access_token': 'ended'});
    await start();
    expect(Backend.on, isTrue);
    expect((await repo.syncProfile(phone: number(2)))!.name, 'Omar Test');
    expect(Backend.session.login!.accessToken, isNot('ended'));
  });

  test('maintenance and an old version close the app, and it opens again', () async {
    final release = {'minimum_version': '1.0.0', 'latest_version': '9.0.0', 'store_url': 'https://store.example/washup', 'maintenance': null};
    final gate = Backend.maybe!.gate;
    await outside('/release', {...release, 'maintenance': {'ar': 'صيانة', 'en': 'Maintenance'}});
    expect(await db.fetchHomeData(), isFalse);
    await until(() => gate.state.value is GateMaintenance, 'the maintenance screen');
    await outside('/release', {...release, 'minimum_version': '2.0.0'});
    expect(await db.fetchHomeData(), isFalse);
    await until(() => gate.state.value is GateUpdate, 'the update screen');
    await outside('/release', release);
    await gate.check();
    expect(gate.state.value, isA<GateOpen>());
  });

  test('deleting the account ends it', () async {
    await repo.deleteAccount();
    expect(repo.currentAuthUser, isNull);
    expect(storage.session, isNull);
  });
}
