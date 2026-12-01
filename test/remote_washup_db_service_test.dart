// Live: talks to the deployed Supabase project. CI skips it (--exclude-tags live, dart_test.yaml).
@Tags(['live'])
library;

import 'dart:io';

import 'package:washup/core/constance/supabase_constants.dart';
import 'package:washup/core/enums/enums.dart';
import 'package:washup/core/local/cache_controller.dart';
import 'package:washup/core/local/cache_helper.dart';
import 'package:washup/core/network/dio_helper.dart';
import 'package:washup/core/services/washup_db_service.dart';
import 'package:washup/core/services/session_service.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:washup/commons/models/customer_model.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _RealHttpOverrides extends HttpOverrides {}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    HttpOverrides.global = _RealHttpOverrides();
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    await CacheController().initSharedPreferences();
    await CacheHelper.init();
    await Supabase.initialize(
      url: SupabaseConstants.supabaseUrl,
      publishableKey: SupabaseConstants.supabasePublishableKey,
    );
    await DioHelper.init();
  });

  tearDown(() {
    Get.reset();
  });

  test('WashUpDbService loads 100% remote data from Supabase without dummy data', () async {
    final db = Get.put(WashUpDbService());

    // Initially all collections should be empty (no mock seeding)
    expect(db.areas.isEmpty, isTrue);
    expect(db.branches.isEmpty, isTrue);
    expect(db.services.isEmpty, isTrue);
    expect(db.offers.isEmpty, isTrue);

    // No made-up area when none is known; Egypt until the countries load
    expect(db.area('any_id'), isNull);
    expect(db.country(null).code, equals('EG'));

    // Fetch from Supabase (Home essentials)
    final success = await db.fetchHomeData();
    expect(success, isTrue);
    expect(db.isSynced.value, isTrue);
    expect(db.hasError.value, isFalse);

    // Verify remote master collections are populated with home limits
    expect(db.areas.length, greaterThanOrEqualTo(8));
    expect(db.branches.length, greaterThanOrEqualTo(1));
    // Offers depend on what the washes run right now; none active is valid.
    expect(db.offers.every((o) => o.id.isNotEmpty), isTrue);

    // Test on-demand branch details fetch, on a branch the live data really has
    final branchId = db.branches.first.id;
    final branch = await db.fetchBranchDetails(branchId);
    expect(branch, isNotNull);
    expect(branch!.name.ar, isNotEmpty);

    final branchServices = db.servicesFor(branchId);
    expect(branchServices, isNotEmpty);

    // Nearest washes around Nasr City, closest first, at most 5
    expect(db.countries.any((c) => c.code == 'AE'), isTrue);
    final paged = await db.discover(lat: 30.0566, lng: 31.3301, country: 'EG', limit: 5);
    expect(paged.length, greaterThan(0));
    expect(paged.length, lessThanOrEqualTo(5));
    for (var i = 1; i < paged.length; i++) {
      expect(paged[i].km, greaterThanOrEqualTo(paged[i - 1].km));
    }

    // Order numbers and check-in codes are assigned by the server (create_order).
    final ticket = db.nextTicket();
    expect(ticket.startsWith('TK-'), isTrue);
  });

  test('SessionService token lifecycle: save, cache, access, and clear', () async {
    final db = Get.put(WashUpDbService());
    await db.fetchHomeData();

    final session = Get.put(SessionService().init());
    const testToken = 'test_jwt_access_token_xyz_123';

    // 1. Initially token is null
    expect(session.accessToken, isNull);

    // 2. Save token
    await session.saveToken(testToken);

    // Verify in-memory access token
    expect(session.accessToken, equals(testToken));
    expect(session.userToken.value, equals(testToken));

    // GAP-070: kept in secure storage only, never as a plain SharedPreferences copy
    expect(CacheController().getter(key: CacheKeys.userToken), isNull);

    // Verify DioHelper Authorization header is updated
    expect(DioHelper.dio.options.headers['Authorization'], equals('Bearer $testToken'));

    // 3. Clear token
    await session.clearToken();

    // Verify in-memory is cleared
    expect(session.accessToken, isNull);
    expect(session.userToken.value, isNull);
    expect(CacheController().getter(key: CacheKeys.userToken), isNull);

    // Verify DioHelper Authorization header reverted to publishable key
    expect(
      DioHelper.dio.options.headers['Authorization'],
      equals('Bearer ${SupabaseConstants.supabasePublishableKey}'),
    );
  });

  test('CustomerModel token serialization and Supabase DB token update', () async {
    final db = Get.put(WashUpDbService());
    await db.fetchHomeData();

    // Add a test customer to test token update
    final testCust = CustomerModel(
      id: 'test_cust_token',
      name: 'Test Customer',
      phone: '+201000000000',
    );
    db.customers.add(testCust);

    const sampleToken = 'sample_db_token_999';

    // Update customer token in local DB
    await db.updateCustomerToken(testCust.id, sampleToken);

    // Verify local model updated
    final updated = db.customerById(testCust.id);
    expect(updated?.accessToken, equals(sampleToken));
    expect(updated?.tokenUpdatedAt, isNotNull);

    // Verify toLocalJson includes access_token
    final json = updated!.toLocalJson();
    expect(json['access_token'], equals(sampleToken));

    // Clear customer token
    await db.updateCustomerToken(testCust.id, null);
    expect(db.customerById(testCust.id)?.accessToken, isNull);
  });
}
