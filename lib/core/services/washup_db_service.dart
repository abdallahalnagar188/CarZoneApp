import 'dart:async';
import 'dart:convert';
import 'dart:developer' as dev;

import 'package:get/get.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../commons/models/area_model.dart';
import '../../commons/models/branch_model.dart';
import '../../commons/models/country_model.dart';
import '../../commons/models/customer_model.dart';
import '../../commons/models/localized_text.dart';
import '../../commons/models/notification_model.dart';
import '../../commons/models/offer_model.dart';
import '../../commons/models/order_model.dart';
import '../../commons/models/review_model.dart';
import '../../commons/models/vehicle_model.dart';
import '../../commons/models/wash_service_model.dart';
import '../backend/app_auth.dart';
import '../backend/backend.dart';
import '../backend/backend_client.dart';
import '../network/api_call.dart';
import 'connectivity_service.dart';
import 'notification_service.dart';
import 'supabase_service.dart';

class WashUpDbService extends GetxService {
  RealtimeChannel? _notificationsChannel;
  String? _notificationsChannelFor;
  RealtimeChannel? _ordersChannel;
  String? _ordersChannelFor;
  Timer? _resubscribeTimer;
  Worker? _reconnectWorker;

  Future<bool>? _homeFetch;

  /// Where the customer is browsing from (set by SessionService), so the home
  /// fetch loads the washes nearest to them in their country.
  ({double lat, double lng, String country}) Function()? origin;

  // Remote reactive collections
  final countries = <CountryModel>[].obs;
  final areas = <AreaModel>[].obs;

  /// Service categories (exterior, interior…) in their display order.
  final categories = <({String id, LocalizedText name})>[].obs;
  final branches = <BranchModel>[].obs;
  final services = <WashServiceModel>[].obs;
  final offers = <OfferModel>[].obs;
  final reviews = <ReviewModel>[].obs;
  final customers = <CustomerModel>[].obs;
  final vehicles = <VehicleModel>[].obs;
  final orders = <OrderModel>[].obs;
  final notifications = <NotificationModel>[].obs;
  final favorites = <String>{}.obs;
  final complaints = <Map<String, dynamic>>[].obs;

  // Remote synchronization state
  final isSyncing = false.obs;
  final isSynced = false.obs;
  final hasError = false.obs;
  final errorMessage = ''.obs;

  WashUpDbService init() {
    _reconnectWorker = ConnectivityService.maybe?.onReconnect(_onReconnected);
    // Only fetch Home essentials on app startup — never download the entire database at once!
    fetchHomeData();
    return this;
  }

  /// Realtime does not replay changes missed while offline: rejoin the
  /// channels and reload what the home screen and live booking show.
  Future<void> _onReconnected() async {
    dev.log('[WashUpDbService] connection back, resyncing');
    await _resubscribeRealtime();
    await fetchHomeData();
  }

  /// Customer id that rows are stored under for [userId] (auth id or customer id).
  String _customerIdFor(String userId) =>
      (customerById(userId) ?? customers.firstWhereOrNull((c) => c.userId == userId))?.id ?? userId;

  static List<T> _rows<T>(dynamic res, T Function(Map<String, dynamic>) fromJson) =>
      (res as List).map((e) => fromJson(Map<String, dynamic>.from(e as Map))).toList();

  void upsertBranches(List<BranchModel> newBranches) {
    for (final b in newBranches) {
      final index = branches.indexWhere((existing) => existing.id == b.id);
      if (index >= 0) {
        // A row without its hours/amenities/photos keeps the ones already loaded.
        branches[index] = BranchModel.keepRelated(b, branches[index]);
      } else {
        branches.add(b);
      }
    }
  }

  /// The branches of a backend reply. Each row carries its hours, amenities and photos, and the services it lists.
  List<BranchModel> _backendBranches(dynamic rows) {
    final list = _rows(rows, BranchModel.fromJson);
    upsertBranches(list);
    upsertServices([
      for (final r in rows as List) ..._rows((r as Map)['services'] ?? const [], WashServiceModel.fromJson),
    ]);
    return list;
  }

  /// Runs a branches query embedding the related tables (hours, amenities,
  /// photos), again without the amenity names if the database refuses them.
  static Future<T> _withRelated<T>(Future<T> Function(String related) query) async {
    try {
      return await query(BranchModel.relatedSelect);
    } on PostgrestException catch (e) {
      dev.log('[WashUpDbService] related select refused (${e.code}): ${e.message}');
      return query(BranchModel.relatedSelectBasic);
    }
  }

  /// Opening hours, amenities and photos of [branchIds] that were loaded
  /// without them (discover_branches returns the branch row only), GAP-016.
  Future<void> _fetchBranchRelated(List<String> branchIds) async {
    final missing = branchIds.where((id) => branch(id)?.detailsLoaded == false).toList();
    if (missing.isEmpty) return;
    try {
      final res = await _withRelated(
        (related) => ApiCall.read(
          () => SupabaseService.client.from('branches').select('id, $related').inFilter('id', missing),
          tag: 'branch hours',
        ),
      );
      for (final r in res as List) {
        final m = Map<String, dynamic>.from(r as Map);
        final i = branches.indexWhere((b) => b.id == m['id']?.toString());
        if (i >= 0) branches[i] = branches[i].withRelated(m);
      }
    } catch (e) {
      // Hours stay unknown: the washes show no hours instead of made-up ones.
      dev.log('[WashUpDbService] branch related rows error: $e');
    }
  }

  void upsertServices(List<WashServiceModel> newServices) {
    for (final s in newServices) {
      final index = services.indexWhere((existing) => existing.id == s.id);
      if (index >= 0) {
        services[index] = s;
      } else {
        services.add(s);
      }
    }
  }

  void upsertReviews(List<ReviewModel> newReviews) {
    for (final r in newReviews) {
      final index = reviews.indexWhere((existing) => existing.id == r.id);
      if (index >= 0) {
        final old = reviews[index];
        // branch_reviews() rows carry no order / customer id (GAP-062): keep the ones already known for the
        // customer's own review, so "already rated" checks keep working.
        reviews[index] = (r.orderId == null && old.orderId != null) || (r.customerId == null && old.customerId != null)
            ? ReviewModel(
                id: r.id,
                customerName: r.customerName,
                branchId: r.branchId,
                serviceName: r.serviceName,
                stars: r.stars,
                comment: r.comment,
                createdAt: r.createdAt,
                orderId: r.orderId ?? old.orderId,
                customerId: r.customerId ?? old.customerId,
                businessId: r.businessId ?? old.businessId,
                serviceId: r.serviceId ?? old.serviceId,
                tags: r.tags,
                reply: r.reply,
              )
            : r;
      } else {
        reviews.add(r);
      }
    }
  }

  void upsertOrders(List<OrderModel> newOrders) {
    for (final o in newOrders) {
      final index = orders.indexWhere((existing) => existing.id == o.id);
      if (index >= 0) {
        orders[index] = o;
      } else {
        orders.add(o);
      }
    }
  }

  // Safe entity accessors with null/empty fallbacks
  BranchModel? branch(String id) => branches.firstWhereOrNull((b) => b.id == id);

  AreaModel? area(String? id) => id == null ? null : areas.firstWhereOrNull((a) => a.id == id);

  CountryModel country(String? code) =>
      countries.firstWhereOrNull((c) => c.code == code) ?? (code == 'EG' || code == null ? CountryModel.egypt : _unknownCountry(code));

  /// A country the table does not list yet: Egypt's money and time are wrong
  /// for it, but it still gets its own code so nothing is shown under Egypt.
  CountryModel _unknownCountry(String code) => CountryModel(
        code: code,
        name: LocalizedText(code, code),
        currency: CountryModel.egypt.currency,
        currencySymbol: CountryModel.egypt.currencySymbol,
        currencyDecimals: 2,
        timezone: CountryModel.egypt.timezone,
        lat: CountryModel.egypt.lat,
        lng: CountryModel.egypt.lng,
      );

  /// The branch's country, through its area.
  CountryModel countryOfBranch(String? branchId) {
    final b = branchId == null ? null : branch(branchId);
    return country(area(b?.areaId)?.countryCode);
  }

  /// A category's name from the database, or the built-in one while it loads.
  String categoryName(String id) => categories.firstWhereOrNull((c) => c.id == id)?.name.value ?? 'cat.$id'.tr;

  List<AreaModel> areasIn(String countryCode) => areas.where((a) => a.countryCode == countryCode).toList();

  /// Countries that have at least one area, for the area picker.
  List<CountryModel> get servedCountries {
    final codes = areas.map((a) => a.countryCode).toSet();
    return countries.where((c) => codes.contains(c.code)).toList();
  }

  WashServiceModel? service(String id) => services.firstWhereOrNull((s) => s.id == id);

  OrderModel? order(String id) => orders.firstWhereOrNull((o) => o.id == id);

  VehicleModel? vehicle(String id) => vehicles.firstWhereOrNull((v) => v.id == id);

  CustomerModel? customerByPhone(String phone) =>
      customers.firstWhereOrNull((c) => c.phone == phone);

  CustomerModel? customerById(String? id) =>
      id == null ? null : customers.firstWhereOrNull((c) => c.id == id);

  List<WashServiceModel> servicesFor(String branchId) =>
      services.where((s) => s.branchId == branchId && s.active).toList();

  List<ReviewModel> reviewsFor(String branchId) =>
      reviews.where((r) => r.branchId == branchId).toList()
        ..sort((a, b) => b.createdAt.compareTo(a.createdAt));

  ({double rating, int count}) ratingFor(String branchId) {
    final list = reviews.where((r) => r.branchId == branchId).toList();
    if (list.isEmpty) return (rating: 0, count: 0);
    final avg = list.fold<int>(0, (s, r) => s + r.stars) / list.length;
    return (rating: avg, count: list.length);
  }

  // Complaint ticket generator (order numbers and codes come from the server)
  static int _ticketCounter = 0;
  String nextTicket() {
    final seq = ++_ticketCounter;
    final now = DateTime.now().microsecondsSinceEpoch;
    return 'TK-${now % 10000000}$seq';
  }

    // Tickets are generated with unique timestamp sequence via nextTicket()

  /// 1. Home Page startup fetch: lightweight call loading ONLY areas, active offers (limit 6),
  /// and top branches (limit 10) for the user's selected area.
  /// Concurrent calls for the same area share one request (splash + service init).
  Future<bool> fetchHomeData() {
    final inFlight = _homeFetch;
    if (inFlight != null) return inFlight;
    final fetch = _fetchHomeData();
    _homeFetch = fetch;
    fetch.whenComplete(() {
      if (identical(_homeFetch, fetch)) _homeFetch = null;
    });
    return fetch;
  }

  Future<bool> _fetchHomeData() async {
    try {
      isSyncing.value = true;
      hasError.value = false;
      errorMessage.value = '';

      final catalogResults = Backend.on ? await _backendCatalog() : await Future.wait<dynamic>([
        ApiCall.read(() => SupabaseService.client.from('areas').select().eq('active', true).order('sort_order'), tag: 'areas'),
        ApiCall.read(() => SupabaseService.client.from('countries').select().eq('active', true).order('sort_order'), tag: 'countries'),
        ApiCall.read(() => SupabaseService.client.from('service_categories').select('id, name').order('id'), tag: 'categories'),
        _fetchOffers(),
      ]);

      areas.assignAll(_rows(catalogResults[0], AreaModel.fromJson));
      countries.assignAll(_rows(catalogResults[1], CountryModel.fromJson));
      categories.assignAll([
        for (final r in catalogResults[2] as List)
          (id: (r as Map)['id'].toString(), name: LocalizedText.fromJson(r['name'])),
      ]..sort((a, b) => _categoryOrder(a.id).compareTo(_categoryOrder(b.id))));
      offers.assignAll(_rows(catalogResults[3], OfferModel.fromJson));

      // The nearest washes in the customer's country; any 20 before a position is known.
      final from = origin?.call() ??
          (Backend.on ? (lat: CountryModel.egypt.lat, lng: CountryModel.egypt.lng, country: CountryModel.egypt.code) : null);
      if (from != null) {
        await discover(lat: from.lat, lng: from.lng, country: from.country, limit: 20, throwOnError: true);
      } else {
        final res = await _withRelated(
          (related) => ApiCall.read(
            () => SupabaseService.client.from('branches').select('*, $related').eq('active', true).limit(20),
            tag: 'home branches',
          ),
        );
        final list = _rows(res, BranchModel.fromJson);
        upsertBranches(list);
        await _fetchPrimaryServices(list.map((b) => b.id).toList());
      }

      // Authenticated user active order lookup only
      final currentUser = AppAuth.user;
      if (currentUser != null) {
        try {
          String? customerId;
          final List custRes = await ApiCall.read<List>(
            () => Backend.on
                ? _backendCustomer()
                : SupabaseService.client.from('customers').select().eq('user_id', currentUser.id).limit(1),
            tag: 'home customer',
          );
          if (custRes.isNotEmpty) {
            final cust = CustomerModel.fromJson(Map<String, dynamic>.from(custRes.first as Map));
            final idx = customers.indexWhere((c) => c.id == cust.id);
            if (idx >= 0) {
              customers[idx] = cust;
            } else {
              customers.add(cust);
            }
            customerId = cust.id;
            fetchVehicles(cust.id);
          }
          // Signed in without a finished profile: there is nothing of theirs to read yet.
          if (Backend.on && customerId == null) return isSynced.value = true;
          final lookupId = customerId ?? currentUser.id;
          final List orderRes = await ApiCall.read<List>(
            () => Backend.on ? _backendOrders(limit: 5) : SupabaseService.client
                .from('orders')
                .select('*, order_items(*), order_events(*)')
                .eq('customer_id', lookupId)
                .order('scheduled_at', ascending: false)
                .order('at', referencedTable: 'order_events')
                .order('position', referencedTable: 'order_items')
                .limit(5),
            tag: 'home orders',
          );
          upsertOrders(_rows(orderRes, OrderModel.fromJson));

          await fetchNotifications(lookupId);
          subscribeToCustomerNotifications(lookupId);
          subscribeToCustomerOrders(lookupId);
        } catch (e) {
          // The catalog loaded; the user's part retries on the next refresh or reconnect.
          dev.log('[WashUpDbService] fetchHomeData user data error: $e');
        }
      }

      isSynced.value = true;
      return true;
    } catch (e) {
      dev.log('[WashUpDbService] fetchHomeData error: $e');
      hasError.value = true;
      errorMessage.value = ApiException.messageFor(e);
      return false;
    } finally {
      isSyncing.value = false;
    }
  }

  /// Areas, countries, service categories and offers, in the order [_fetchHomeData] reads them.
  static Future<List<dynamic>> _backendCatalog() async {
    final home = await ApiCall.read(() => Backend.api.open('/customer/home'), tag: 'home');
    return [home['areas'], home['countries'], home['service_categories'], home['offers']];
  }

  /// The signed-in customer's row, or nothing before the profile is finished.
  static Future<List<dynamic>> _backendCustomer() async {
    final row = await Backend.api.get('/customer/me');
    return [if (row != null) row];
  }

  /// One page of the customer's orders; their branches are cached with them.
  Future<List<dynamic>> _backendOrders({required int limit, int offset = 0}) async {
    final page = await Backend.api.get('/customer/orders', {'limit': limit, 'offset': offset});
    _backendBranches(page['branches']);
    return page['orders'] as List;
  }

  /// Live offers with their branches and, where the database lets the app read
  /// them, their categories (create_order's offer rule, GAP-034).
  static Future<dynamic> _fetchOffers() async {
    final client = SupabaseService.client;
    try {
      return await ApiCall.read(
        () => client.from('offers').select('*, offer_branches(branch_id), offer_categories(category_id)').eq('status', 'active').limit(8),
        tag: 'offers',
      );
    } on PostgrestException catch (e) {
      // offer_categories not readable yet (migration 20261126120000 not applied).
      dev.log('[WashUpDbService] offers without categories (${e.code}): ${e.message}');
      return ApiCall.read(
        () => client.from('offers').select('*, offer_branches(branch_id)').eq('status', 'active').limit(8),
        tag: 'offers',
      );
    }
  }

  /// Washes around a point, nearest first (the discover_branches RPC). Each
  /// row carries its distance and lowest primary price; the branches and
  /// their primary services are cached for the screens that list them.
  Future<List<({BranchModel branch, double km, num? fromPrice})>> discover({
    required double lat,
    required double lng,
    String? country,
    String? category,
    String? query,
    double? maxKm,
    int limit = 20,
    int offset = 0,
    bool throwOnError = false,
  }) async {
    try {
      if (Backend.on) {
        final text = query?.trim() ?? '';
        final page = await ApiCall.read(
          () => Backend.api.open('/customer/branches', {
            'lat': lat,
            'lng': lng,
            'country': country,
            'category': category,
            'query': text.isEmpty ? null : text,
            'max_km': maxKm,
            'limit': limit,
            'offset': offset,
          }),
          tag: 'discover branches',
        );
        final rows = page['branches'] as List;
        return [
          for (final (i, b) in _backendBranches(rows).indexed)
            (branch: b, km: (rows[i]['km'] as num).toDouble(), fromPrice: rows[i]['from_price'] as num?),
        ];
      }
      final res = await ApiCall.read(
        () => SupabaseService.client.rpc('discover_branches', params: {
          'p_lat': lat,
          'p_lng': lng,
          'p_country': country,
          'p_category': category,
          'p_query': (query?.trim().isEmpty ?? true) ? null : query!.trim(),
          'p_max_km': maxKm,
          'p_limit': limit,
          'p_offset': offset,
        }),
        tag: 'discover branches',
      );
      final rows = [
        for (final r in res as List)
          (
            branch: BranchModel.fromJson(Map<String, dynamic>.from((r as Map)['branch'] as Map)),
            km: (r['km'] as num).toDouble(),
            fromPrice: r['from_price'] as num?,
          ),
      ];
      upsertBranches(rows.map((r) => r.branch).toList());
      final ids = rows.map((r) => r.branch.id).toList();
      await Future.wait([_fetchPrimaryServices(ids), _fetchBranchRelated(ids)]);
      // The cached branches now carry their hours, amenities and photos.
      return [for (final r in rows) (branch: branch(r.branch.id) ?? r.branch, km: r.km, fromPrice: r.fromPrice)];
    } catch (e) {
      dev.log('[WashUpDbService] discover error: $e');
      if (throwOnError) rethrow;
      return const [];
    }
  }

  static const _knownCategoryOrder = ['exterior', 'interior', 'full', 'deep'];

  /// The four first categories keep the order the home screen always had.
  static int _categoryOrder(String id) {
    final i = _knownCategoryOrder.indexOf(id);
    return i < 0 ? 100 : i;
  }

  /// Primary services of [branchIds] not loaded yet, so their prices show.
  Future<void> _fetchPrimaryServices(List<String> branchIds) async {
    final missing = branchIds.where((id) => !services.any((s) => s.branchId == id)).toList();
    if (missing.isEmpty) return;
    final res = await ApiCall.read(
      () => SupabaseService.client.from('services').select().inFilter('branch_id', missing).eq('type', 'primary'),
      tag: 'primary services',
    );
    upsertServices(_rows(res, WashServiceModel.fromJson));
  }

  /// Wash Details Page fetch: loads single branch info, its specific services, and recent reviews.
  /// On failure returns the cached branch (if any), or rethrows with [throwOnError].
  Future<BranchModel?> fetchBranchDetails(String branchId, {bool throwOnError = false}) async {
    try {
      if (Backend.on) {
        final [row, latest] = await Future.wait<dynamic>([
          ApiCall.read(() => Backend.api.open('/customer/branches/$branchId'), tag: 'branch'),
          ApiCall.read(() => Backend.api.open('/customer/branches/$branchId/reviews', {'limit': 25}), tag: 'branch reviews'),
        ]);
        // Only what is offered now is listed: a service switched off meanwhile must go.
        services.removeWhere((s) => s.branchId == branchId);
        _backendBranches([row]);
        upsertReviews(_rows(latest, ReviewModel.fromJson));
        return branch(branchId);
      }
      final client = SupabaseService.client;
      final results = await Future.wait<dynamic>([
        _withRelated(
          (related) => ApiCall.read(
            () => client.from('branches').select('*, $related').eq('id', branchId).maybeSingle(),
            tag: 'branch',
          ),
        ),
        ApiCall.read(() => client.from('services').select().eq('branch_id', branchId), tag: 'branch services'),
        // Public columns only (GAP-062): no customer id or wash report reason; newest first, at most 25.
        ApiCall.read(
          () => client.rpc('branch_reviews', params: {'p_branch_id': branchId, 'p_limit': 25}),
          tag: 'branch reviews',
        ),
      ]);

      if (results[0] != null) {
        final b = BranchModel.fromJson(Map<String, dynamic>.from(results[0] as Map));
        upsertBranches([b]);
      }
      if (results[1] is List) {
        upsertServices(_rows(results[1], WashServiceModel.fromJson));
      }
      if (results[2] is List) {
        upsertReviews(_rows(results[2], ReviewModel.fromJson));
      }

      return branch(branchId);
    } catch (e) {
      dev.log('[WashUpDbService] fetchBranchDetails error: $e');
      if (e is BackendRefusal && e.status == 404) return branch(branchId);
      if (throwOnError) rethrow;
      return branch(branchId);
    }
  }

  /// 5. Bookings Page fetch: loads user's bookings with pagination (.range).
  /// Orders per page of the Bookings tab.
  static const bookingsPageSize = 15;

  Future<List<OrderModel>> fetchUserBookings({
    required String userId,
    int page = 0,
    int pageSize = bookingsPageSize,
    bool throwOnError = false,
  }) async {
    try {
      final effectiveCustId = _customerIdFor(userId);
      final from = page * pageSize;
      final to = from + pageSize - 1;

      final res = await ApiCall.read<List>(
        () => Backend.on ? _backendOrders(limit: pageSize, offset: from) : SupabaseService.client
            .from('orders')
            .select('*, order_items(*), order_events(*)')
            .eq('customer_id', effectiveCustId)
            .order('scheduled_at', ascending: false)
            // Timelines in order (GAP-039).
            .order('at', referencedTable: 'order_events')
            .order('position', referencedTable: 'order_items')
            .range(from, to),
        tag: 'bookings page $page',
      );

      final list = _rows(res, OrderModel.fromJson);
      upsertOrders(list);
      return list;
    } catch (e) {
      dev.log('[WashUpDbService] fetchUserBookings error: $e');
      if (throwOnError) rethrow;
      return [];
    }
  }

  /// Alias for backward compatibility that delegates to fetchHomeData
  Future<bool> fetchFromSupabase() => fetchHomeData();

  /// Load favorites for specific user from Supabase.
  Future<void> loadFavorites(String userId) async {
    try {
      if (Backend.on) {
        final rows = await ApiCall.read(() => Backend.api.get('/customer/favorites'), tag: 'favorites');
        favorites.assignAll(_backendBranches(rows).map((b) => b.id));
        return;
      }
      final effectiveCustId = _customerIdFor(userId);
      final res = await ApiCall.read(
        () => SupabaseService.client.from('customer_favorites').select('branch_id').eq('customer_id', effectiveCustId),
        tag: 'favorites',
      );
      final set = (res as List).map((e) => e['branch_id'].toString()).toSet();
      favorites.assignAll(set);
    } catch (e) {
      dev.log('[WashUpDbService] Error loading favorites from Supabase: $e');
    }
  }

  /// Load vehicles for specific user from Supabase.
  Future<List<VehicleModel>> fetchVehicles(String userId) async {
    try {
      final effectiveCustId = _customerIdFor(userId);
      final res = await ApiCall.read<dynamic>(
        () => Backend.on ? Backend.api.get('/customer/vehicles') : SupabaseService.client
            .from('vehicles')
            .select()
            .eq('customer_id', effectiveCustId)
            .order('created_at', ascending: true),
        tag: 'vehicles',
      );

      final list = _rows(res, VehicleModel.fromJson);
      vehicles.removeWhere((v) => v.customerId == effectiveCustId);
      vehicles.addAll(list);
      return list;
    } catch (e) {
      dev.log('[WashUpDbService] Error fetching vehicles from Supabase: $e');
      return [];
    }
  }

  /// Toggle favorite on branch for user in Supabase. The change shows at once
  /// and is undone when the server call fails; returns whether it was saved.
  Future<bool> toggleFavorite(String branchId, String userId) async {
    final effectiveCustId = _customerIdFor(userId);
    final removing = favorites.contains(branchId);

    if (removing) {
      favorites.remove(branchId);
    } else {
      favorites.add(branchId);
    }
    try {
      if (removing) {
        await ApiCall.write<dynamic>(
          () => Backend.on
              ? Backend.api.delete('/customer/favorites/$branchId')
              : SupabaseService.client
                  .from('customer_favorites')
                  .delete()
                  .eq('customer_id', effectiveCustId)
                  .eq('branch_id', branchId),
          tag: 'remove favorite',
        );
      } else {
        await ApiCall.write<dynamic>(
          () => Backend.on ? Backend.api.put('/customer/favorites/$branchId') : SupabaseService.client.from('customer_favorites').upsert(
            {
              'customer_id': effectiveCustId,
              'branch_id': branchId,
            },
            onConflict: 'customer_id,branch_id',
            ignoreDuplicates: true,
          ),
          tag: 'add favorite',
        );
      }
      return true;
    } catch (e) {
      dev.log('[WashUpDbService] Error toggling favorite in Supabase: $e');
      if (removing) {
        favorites.add(branchId);
      } else {
        favorites.remove(branchId);
      }
      return false;
    }
  }

  // Remote Write Operations (orders go through OrderService RPCs)
  /// Throws [ApiException] on a connection failure, or the server's error. [isNew] is a car that was never saved.
  Future<void> saveVehicle(VehicleModel vehicle, {bool isNew = false}) async {
    try {
      if (Backend.on) {
        final body = {
          'make': vehicle.make,
          'model': vehicle.model,
          'year': vehicle.year,
          'color': vehicle.color,
          'plate': vehicle.plate,
          if (vehicle.isDefault) 'is_default': true,
        };
        if (!isNew) {
          await ApiCall.write(() => Backend.api.patch('/customer/vehicles/${vehicle.id}', body), tag: 'save vehicle');
          return;
        }
        final row = await ApiCall.write(() => Backend.api.post('/customer/vehicles', body: body), tag: 'add vehicle');
        // The server names the car; a booking needs that id.
        final index = vehicles.indexOf(vehicle);
        if (index >= 0) vehicles[index] = VehicleModel.fromJson(Map<String, dynamic>.from(row as Map));
        return;
      }
      final client = SupabaseService.client;
      if (vehicle.isDefault) {
        // Ensure at most one default vehicle exists by unsetting others first
        await ApiCall.write(
          () => client
              .from('vehicles')
              .update({'is_default': false})
              .eq('customer_id', vehicle.customerId)
              .neq('id', vehicle.id),
          tag: 'unset default vehicle',
        );
      }
      await ApiCall.write(() => client.from('vehicles').upsert(vehicle.toJson()), tag: 'save vehicle');
    } catch (e) {
      dev.log('[WashUpDbService] Error saving vehicle to Supabase: $e');
      rethrow;
    }
  }

  /// Returns whether the server deleted it.
  Future<bool> deleteVehicle(String id) async {
    try {
      await ApiCall.write<dynamic>(
        () => Backend.on
            ? Backend.api.delete('/customer/vehicles/$id')
            : SupabaseService.client.from('vehicles').delete().eq('id', id),
        tag: 'delete vehicle',
      );
      return true;
    } catch (e) {
      dev.log('[WashUpDbService] Error deleting vehicle from Supabase: $e');
      return false;
    }
  }

  /// Throws when the review was not saved, so the screen does not claim it was. Returns the id it was saved under.
  Future<String> saveReview(ReviewModel review) async {
    if (Backend.on) {
      final row = await ApiCall.write(
        () => Backend.api.put('/customer/orders/${review.orderId}/review', body: {
          'stars': review.stars,
          'comment': review.comment,
          'tags': review.tags,
        }),
        tag: 'save review',
      );
      return row['id'].toString();
    }
    await ApiCall.write(() => SupabaseService.client.from('reviews').upsert(review.toJson()), tag: 'save review');
    return review.id;
  }

  /// Every review the customer wrote, so the rate prompts (home, notifications,
  /// booking details) skip visits that are already rated.
  Future<void> fetchMyReviews(String customerId) async {
    try {
      final rows = await ApiCall.read<dynamic>(
        () => Backend.on
            ? Backend.api.get('/customer/reviews')
            : SupabaseService.client.from('reviews').select().eq('customer_id', customerId),
        tag: 'my reviews',
      );
      upsertReviews(_rows(rows, ReviewModel.fromJson));
    } catch (e) {
      dev.log('[WashUpDbService] Error loading the customer reviews: $e');
    }
  }

  /// The customer's review of [orderId], if any: only branch reviews are cached
  /// otherwise, so a booking reopened later would offer to rate it again.
  Future<void> fetchOrderReview(String orderId) async {
    try {
      final rows = await ApiCall.read<dynamic>(
        () => Backend.on
            ? Backend.api.get('/customer/reviews')
            : SupabaseService.client.from('reviews').select().eq('order_id', orderId).limit(1),
        tag: 'order review',
      );
      upsertReviews(_rows(rows, ReviewModel.fromJson));
    } catch (e) {
      dev.log('[WashUpDbService] Error loading the order review: $e');
    }
  }

  Future<void> saveCustomer(CustomerModel customer) async {
    try {
      await ApiCall.write(() => SupabaseService.client.from('customers').upsert(customer.toJson()), tag: 'save customer');
    } catch (e) {
      dev.log('[WashUpDbService] Error saving customer to Supabase: $e');
    }
  }

  /// Saves the columns a customer may change on their own row (the server's
  /// guard trigger keeps phone, status and the auth link). Throws when the
  /// server did not save it, so the screen never claims a save that failed.
  Future<void> updateCustomerProfile(String customerId, Map<String, dynamic> changes) async {
    await ApiCall.write<dynamic>(
      () => Backend.on
          ? Backend.api.patch('/customer/me', changes)
          : SupabaseService.client.from('customers').update(changes).eq('id', customerId).select('id').single(),
      tag: 'update customer',
    );
  }

  Future<void> updateCustomerToken(String customerId, String? token) async {
    try {
      final cust = customerById(customerId);
      if (cust != null) {
        cust.accessToken = token;
        cust.tokenUpdatedAt = DateTime.now();
        customers.refresh();
      }

      if (Backend.on) {
        if (token == null || token.isEmpty || !Backend.session.signedIn) return;
        await ApiCall.write(
          () => Backend.api.post('/customer/push/register', body: {
            'token': token,
            'platform': GetPlatform.isIOS ? 'ios' : 'android',
            if (Backend.api.version.isNotEmpty) 'app_version': Backend.api.version,
          }),
          tag: 'save push device',
        );
        return;
      }
      final authUser = SupabaseService.client.auth.currentUser;
      if (authUser != null) {
        // Only store real device push tokens (never Supabase JWTs which start with 'eyJ')
        if (token != null && token.isNotEmpty && !token.startsWith('eyJ')) {
          final platformStr = GetPlatform.isIOS ? 'ios' : 'android';
          await ApiCall.write(
            () => SupabaseService.client.from('push_devices').upsert(
              {
                'user_id': authUser.id,
                'app': 'customer',
                'platform': platformStr,
                'token': token,
                'last_seen_at': DateTime.now().toUtc().toIso8601String(),
              },
              onConflict: 'token',
            ),
            tag: 'save push device',
          );
        }
        // Signing out no longer deletes every push device of the auth user: the
        // same account may also be signed in to the owner app or on another
        // phone. NotificationService.unregisterDevice removes only this
        // device's customer-app token (GAP-094).
      }
    } catch (e) {
      dev.log('[WashUpDbService] Error updating customer push device in Supabase: $e');
    }
  }

  /// Tells the server this device shows [orderId] in its live booking widget,
  /// so status changes are pushed to the widget while the app is closed.
  Future<bool> followLiveBooking({
    required String orderId,
    required String fcmToken,
    String? activityToken,
    required String locale,
  }) async {
    try {
      await ApiCall.write<dynamic>(
        () => Backend.on ? Backend.api.put('/customer/orders/$orderId/live-devices', body: {
          'platform': GetPlatform.isIOS ? 'ios' : 'android',
          'fcm_token': fcmToken,
          if (activityToken != null) 'activity_token': activityToken,
          'locale': locale == 'en' ? 'en' : 'ar',
        }) : SupabaseService.client.from('live_booking_devices').upsert(
          {
            'order_id': orderId,
            'platform': GetPlatform.isIOS ? 'ios' : 'android',
            'fcm_token': fcmToken,
            'activity_token': activityToken,
            'locale': locale,
            'updated_at': DateTime.now().toUtc().toIso8601String(),
          },
          onConflict: 'order_id,fcm_token',
        ),
        tag: 'follow live booking',
      );
      return true;
    } catch (e) {
      dev.log('[WashUpDbService] followLiveBooking error: $e');
      return false;
    }
  }

  Future<void> unfollowLiveBooking(String orderId, String fcmToken) async {
    try {
      await ApiCall.write<dynamic>(
        () => Backend.on ? Backend.api.delete('/customer/orders/$orderId/live-devices', body: {'fcm_token': fcmToken}) : SupabaseService.client
            .from('live_booking_devices')
            .delete()
            .eq('order_id', orderId)
            .eq('fcm_token', fcmToken),
        tag: 'unfollow live booking',
      );
    } catch (e) {
      dev.log('[WashUpDbService] unfollowLiveBooking error: $e');
    }
  }

  Future<void> markNotificationRead(String notifId) async {
    try {
      await ApiCall.write<dynamic>(
        () => Backend.on
            ? Backend.api.post('/customer/notifications/$notifId/read')
            : SupabaseService.client.from('customer_notifications').update({'read': true}).eq('id', notifId),
        tag: 'mark notification read',
      );
    } catch (e) {
      dev.log('[WashUpDbService] Error updating notification in Supabase: $e');
    }
  }

  Future<void> markAllNotificationsRead(String userId) async {
    try {
      final effectiveCustId = _customerIdFor(userId);
      await ApiCall.write<dynamic>(
        () => Backend.on ? Backend.api.post('/customer/notifications/read-all') : SupabaseService.client
            .from('customer_notifications')
            .update({'read': true})
            .eq('customer_id', effectiveCustId),
        tag: 'mark all notifications read',
      );
    } catch (e) {
      dev.log('[WashUpDbService] Error updating all notifications in Supabase: $e');
    }
  }

  /// Saves a new complaint and returns the ticket the database gave it.
  /// A plain insert: customers may not update complaints, so an upsert is refused.
  Future<String> insertComplaint(Map<String, dynamic> complaint) async {
    final row = await ApiCall.write<dynamic>(
      () => Backend.on
          ? Backend.api.post('/customer/complaints', body: {
              for (final key in const ['order_id', 'category', 'description']) key: complaint[key],
            })
          : SupabaseService.client.from('complaints').insert(complaint).select('ticket').single(),
      tag: 'save complaint',
    );
    return row['ticket'] as String;
  }

  CustomerModel registerCustomer(String authId, String phone, String name) {
    final row = CustomerModel(id: authId, name: name, phone: phone);
    customers.add(row);
    saveCustomer(row);
    return row;
  }

  Future<List<NotificationModel>> fetchNotifications(String customerId, {bool throwOnError = false}) async {
    try {
      final res = await ApiCall.read<dynamic>(
        () => Backend.on ? Backend.api.get('/customer/notifications', {'limit': 50}) : SupabaseService.client
            .from('customer_notifications')
            .select()
            .eq('customer_id', customerId)
            .order('created_at', ascending: false)
            .limit(50),
        tag: 'notifications',
      );
      final list = _rows(res, NotificationModel.fromJson);
      notifications.assignAll(list);
      return list;
    } catch (e) {
      dev.log('[WashUpDbService] fetchNotifications error: $e');
      if (throwOnError) rethrow;
      return [];
    }
  }

  /// Order changes made by the wash (vendor dashboard) arrive live, so the
  /// bookings screens and the live booking widget follow without a refresh.
  void subscribeToCustomerOrders(String customerId) {
    if (Backend.on) return _followBackend(customerId);
    if (_ordersChannelFor == customerId && _ordersChannel != null) return;
    _removeChannel(_ordersChannel);
    _ordersChannel = null;
    _ordersChannelFor = customerId;
    try {
      _ordersChannel = SupabaseService.client
          .channel('public:orders:$customerId')
          .onPostgresChanges(
            event: PostgresChangeEvent.all,
            schema: 'public',
            table: 'orders',
            filter: PostgresChangeFilter(
              type: PostgresChangeFilterType.eq,
              column: 'customer_id',
              value: customerId,
            ),
            callback: (payload) {
              final id = (payload.newRecord['id'] ?? payload.oldRecord['id'])?.toString();
              if (id == null) return;
              if (payload.eventType == PostgresChangeEvent.delete) {
                orders.removeWhere((o) => o.id == id);
              } else {
                refreshOrder(id);
              }
            },
          )
          .subscribe((status, error) => _onChannelStatus('orders', status, error));
    } catch (e) {
      dev.log('[WashUpDbService] subscribeToCustomerOrders error: $e');
    }
  }

  /// Orders and notifications arrive over one connection. Changes made while it was down are read when it is back.
  void _followBackend(String customerId) {
    Backend.maybe!.events.start(
      onChange: (kind, id) => kind == 'order' ? refreshOrder(id) : _readNewNotifications(customerId),
      onReconnected: () {
        orders.where((o) => o.status.isUpcoming).map((o) => o.id).toList().forEach(refreshOrder);
        _readNewNotifications(customerId);
      },
    );
  }

  /// Reads the list again and shows those that were not in it.
  Future<void> _readNewNotifications(String customerId) async {
    final known = notifications.map((n) => n.id).toSet();
    for (final n in (await fetchNotifications(customerId)).reversed) {
      if (!known.contains(n.id) && !n.read) _alert(n);
    }
  }

  static void _alert(NotificationModel notif) {
    if (!Get.isRegistered<NotificationService>()) return;
    final isArabic = Get.locale?.languageCode == 'ar';
    NotificationService.to.showLocalNotification(
      title: isArabic ? notif.title.ar : notif.title.en,
      body: isArabic ? notif.body.ar : notif.body.en,
      payload: jsonEncode({'order_id': notif.orderId, 'type': notif.type}),
    );
  }

  /// Reloads one order with its items and status history.
  Future<void> refreshOrder(String orderId, {bool throwOnError = false}) async {
    try {
      final res = await ApiCall.read<dynamic>(
        () => Backend.on ? Backend.api.get('/customer/orders/$orderId') : SupabaseService.client
            .from('orders')
            .select('*, order_items(*), order_events(*)')
            .eq('id', orderId)
            .order('at', referencedTable: 'order_events')
            .maybeSingle(),
        tag: 'order',
      );
      if (res == null) return;
      upsertOrders([OrderModel.fromJson(Map<String, dynamic>.from(res as Map))]);
      orders.refresh();
    } catch (e) {
      dev.log('[WashUpDbService] refreshOrder error: $e');
      if (e is BackendRefusal && e.status == 404) return;
      if (throwOnError) rethrow;
    }
  }

  void subscribeToCustomerNotifications(String customerId) {
    if (Backend.on) return _followBackend(customerId);
    if (_notificationsChannelFor == customerId && _notificationsChannel != null) return;
    _removeChannel(_notificationsChannel);
    _notificationsChannel = null;
    _notificationsChannelFor = customerId;
    try {
      _notificationsChannel = SupabaseService.client
          .channel('public:customer_notifications:$customerId')
          .onPostgresChanges(
            event: PostgresChangeEvent.insert,
            schema: 'public',
            table: 'customer_notifications',
            filter: PostgresChangeFilter(
              type: PostgresChangeFilterType.eq,
              column: 'customer_id',
              value: customerId,
            ),
            callback: (payload) {
              try {
                final newRecord = payload.newRecord;
                final notif = NotificationModel.fromJson(newRecord);
                if (!notifications.any((n) => n.id == notif.id)) {
                  notifications.insert(0, notif);
                  _alert(notif);
                }
              } catch (e) {
                dev.log('[WashUpDbService] Realtime notification parse error: $e');
              }
            },
          )
          .subscribe((status, error) => _onChannelStatus('notifications', status, error));
    } catch (e) {
      dev.log('[WashUpDbService] subscribeToCustomerNotifications error: $e');
    }
  }

  /// The realtime client rejoins on its own after short drops. A channel that
  /// still errors while we are online is rebuilt after a pause; offline, the
  /// reconnect handler rebuilds it.
  void _onChannelStatus(String name, RealtimeSubscribeStatus status, Object? error) {
    dev.log('[WashUpDbService] $name channel: ${status.name}${error == null ? '' : ' ($error)'}');
    if (status != RealtimeSubscribeStatus.channelError && status != RealtimeSubscribeStatus.timedOut) return;
    if (!ConnectivityService.online) return;
    _resubscribeTimer?.cancel();
    _resubscribeTimer = Timer(const Duration(seconds: 10), () {
      if (ConnectivityService.online) _resubscribeRealtime();
    });
  }

  Future<void> _resubscribeRealtime() async {
    _resubscribeTimer?.cancel();
    if (Backend.on) return Backend.maybe!.events.wake();
    final ordersFor = _ordersChannelFor;
    final notificationsFor = _notificationsChannelFor;
    final stale = [_ordersChannel, _notificationsChannel];
    _ordersChannel = null;
    _notificationsChannel = null;
    // Leave the old topics first: a leave sent after the new join would close it.
    await Future.wait(stale.map(_removeChannel));
    if (ordersFor != null && _ordersChannel == null) subscribeToCustomerOrders(ordersFor);
    if (notificationsFor != null && _notificationsChannel == null) {
      subscribeToCustomerNotifications(notificationsFor);
    }
  }

  Future<void> _removeChannel(RealtimeChannel? channel) async {
    if (channel == null) return;
    try {
      await SupabaseService.client.removeChannel(channel).timeout(const Duration(seconds: 5));
    } catch (e) {
      dev.log('[WashUpDbService] removeChannel error: $e');
    }
  }

  /// Local-only notification (list + banner). Real notifications are created
  /// on the server (customer_notifications) and arrive through realtime / push.
  void notify({
    required String userId,
    required String type,
    required LocalizedText title,
    required LocalizedText body,
    String? orderId,
  }) {
    final notif = NotificationModel(
      id: 'cn_${DateTime.now().microsecondsSinceEpoch}',
      userId: userId,
      type: type,
      title: title,
      body: body,
      orderId: orderId,
      createdAt: DateTime.now(),
    );
    notifications.insert(0, notif);

    try {
      if (Get.isRegistered<NotificationService>()) {
        final isArabic = Get.locale?.languageCode == 'ar';
        NotificationService.to.showLocalNotification(
          title: isArabic ? title.ar : title.en,
          body: isArabic ? body.ar : body.en,
          payload: jsonEncode({'order_id': orderId, 'type': type}),
        );
      }
    } catch (e) {
      dev.log('[WashUpDbService] Local notification alert error: $e');
    }
  }

  @override
  void onClose() {
    _reconnectWorker?.dispose();
    _resubscribeTimer?.cancel();
    _removeChannel(_notificationsChannel);
    _removeChannel(_ordersChannel);
    super.onClose();
  }
}
