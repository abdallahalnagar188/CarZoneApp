import 'dart:developer' as dev;

import 'package:flutter/foundation.dart';
import 'package:get/get.dart';

import 'package:geocoding/geocoding.dart';
import 'package:geolocator/geolocator.dart';

import '../../commons/models/area_model.dart';
import '../../commons/models/country_model.dart';
import '../../commons/models/customer_model.dart';
import '../backend/app_auth.dart';
import '../backend/backend.dart';
import '../enums/enums.dart';
import '../local/cache_controller.dart';
import '../local/cache_helper.dart';
import '../network/api_call.dart';
import '../network/dio_helper.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../helpers/auth_guard.dart';
import '../helpers/format_helper.dart';
import '../helpers/phone_helper.dart';
import '../routing/app_routes.dart';
import '../../features/auth/presentaion/controllers/auth_controller.dart';

import 'washup_db_service.dart';
import 'connectivity_service.dart';
import 'location_service.dart';
import 'notification_service.dart';
import 'supabase_service.dart';

class SessionService extends GetxService {
  final user = Rxn<CustomerModel>();
  final userToken = RxnString();

  /// The area picked (or found near the customer); empty to browse around the
  /// position, or the country's centre, with no area.
  final areaId = ''.obs;

  /// The country browsed: from the location, an area or country pick, or the
  /// customer's phone number, in that order.
  final countryCode = 'EG'.obs;

  /// The device's address (district and street), shown in the header while
  /// browsing around the real position.
  final placeName = RxnString();

  /// The country the device is really in, from its position; null until
  /// located. Area and country picks never change it, so a customer cannot
  /// book in another country by picking it (see [canBookIn]).
  final deviceCountry = RxnString();

  /// Real device position; null until located or after a manual area pick.
  final position = Rxn<Position>();

  /// An area further than this from the customer is not "their" area.
  static const _areaRadiusKm = 25.0;

  String? returnRoute;
  dynamic returnArguments;
  void Function()? pendingAction;

  WashUpDbService get _db => Get.find<WashUpDbService>();

  bool get isLoggedIn => user.value != null;

  String? get userId => user.value?.id;

  String? get accessToken => userToken.value;

  AreaModel? get area => _db.area(areaId.value.isEmpty ? null : areaId.value);

  CountryModel get country => _db.country(countryCode.value);

  double get lat => position.value?.latitude ?? area?.lat ?? country.lat;

  double get lng => position.value?.longitude ?? area?.lng ?? country.lng;

  /// What the header shows: the real address, else the area, else the country.
  String get locationLabel => placeName.value ?? area?.name.value ?? country.name.value;

  /// The customer's own country: where the device is, else the country browsed.
  String get homeCountry => deviceCountry.value ?? countryCode.value;

  /// Bookings stay inside the customer's own country.
  bool canBookIn(String branchCountry) => branchCountry == homeCountry;

  SessionService init() {
    ensureValidSession();
    _restoreUser();
    _restoreToken();

    // Listen to customers list updates from Supabase so profile is restored
    // as soon as remote data arrives
    ever(_db.customers, (_) {
      if (user.value == null) {
        _restoreUser();
      }
    });

    // Listen to Supabase auth state changes
    AppAuth.changes.listen((data) async {
      final authUser = data.session?.user;
      final sessionToken = data.session?.accessToken;

      if (authUser != null) {
        if (sessionToken != null) {
          await saveToken(sessionToken);
        }
        // An hourly token refresh or an update of the auth user (Apple name,
        // phone change) only brings a new token: no reload of the profile,
        // cars, reviews and favorites (GAP-070).
        if (data.event == AuthChangeEvent.tokenRefreshed || data.event == AuthChangeEvent.userUpdated) {
          return;
        }
        // A Google/Apple sign-up confirming its phone: the login screens
        // finish it themselves (GAP-067), so do not open profile setup again.
        if (Get.isRegistered<AuthController>() && Get.find<AuthController>().verifyingSocialPhone) {
          return;
        }
        // Customer ids (cu_…) are not auth ids: match the row by its user_id.
        final cust = _db.customers.firstWhereOrNull((c) => c.userId == authUser.id) ?? _db.customerById(authUser.id);
        if (cust != null) {
          await signIn(cust, token: sessionToken);
          if (Get.currentRoute == Routes.loginRoute || Get.currentRoute == Routes.otpRoute) {
            AuthGuard.completeLogin();
          }
        } else {
          await refreshProfile();
          if (user.value != null) {
            if (Get.currentRoute == Routes.loginRoute || Get.currentRoute == Routes.otpRoute) {
              AuthGuard.completeLogin();
            }
          } else {
            // New OAuth user without customer profile yet -> navigate to profile setup
            if (Get.currentRoute == Routes.loginRoute || Get.currentRoute == Routes.otpRoute) {
              if (Get.isRegistered<AuthController>()) {
                final authCtrl = Get.find<AuthController>();
                final name = authUser.userMetadata?['full_name'] ?? authUser.userMetadata?['name'] ?? '';
                if (name.toString().isNotEmpty) {
                  authCtrl.nameController.text = name.toString();
                }
              }
              Get.toNamed(Routes.profileSetupRoute);
            }
          }
        }
        await _db.loadFavorites(authUser.id);
      } else if (data.event == AuthChangeEvent.signedOut) {
        await clearToken();
        user.value = null;
        _db.favorites.clear();
      }
    });

    // Signed in while offline: the customer profile could not load yet.
    ConnectivityService.maybe?.onReconnect(() {
      if (user.value == null && AppAuth.user != null) refreshProfile();
    });

    final cachedDevice = CacheController().getter(key: CacheKeys.deviceCountry);
    if (cachedDevice is String && cachedDevice.isNotEmpty) deviceCountry.value = cachedDevice;
    final cachedArea = CacheController().getter(key: CacheKeys.areaId);
    if (cachedArea is String) areaId.value = cachedArea;
    final cachedCountry = CacheController().getter(key: CacheKeys.countryCode);
    if (cachedCountry is String && cachedCountry.isNotEmpty) {
      countryCode.value = cachedCountry;
    } else {
      // Until a location or a pick says otherwise, the phone number's country.
      ever(user, (u) {
        final c = u == null ? null : PhoneHelper.fromE164(u.phone);
        if (c != null && CacheController().getter(key: CacheKeys.countryCode) == null) countryCode.value = c.iso.name;
      });
    }
    _db.origin = () => (lat: lat, lng: lng, country: countryCode.value);
    locate();
    return this;
  }

  Future<void> _restoreToken() async {
    try {
      final secure = await CacheHelper.safeRead(key: CacheKeys.userToken.name);
      if (secure != null && secure.isNotEmpty) {
        userToken.value = secure;
      }
      // The token lives in secure storage only; drop the plain copy older
      // versions kept in SharedPreferences (GAP-070).
      await CacheController().setter(key: CacheKeys.userToken, value: null);

      // Check current Supabase active session token as definitive source
      final activeToken = AppAuth.accessToken;
      if (activeToken != null && activeToken.isNotEmpty) {
        userToken.value = activeToken;
      }

      if (userToken.value != null) {
        await DioHelper.updateHeadersManually();
      }
    } catch (e) {
      dev.log('[SessionService] _restoreToken error: $e');
    }
  }

  void _restoreUser() {
    final cache = CacheController();
    final id = cache.getter(key: CacheKeys.userId);
    if (id is String) user.value = _db.customerById(id);

    // If no cached user or not found in local db, check Supabase auth
    if (user.value == null) {
      final authUser = AppAuth.user;
      if (authUser != null) {
        user.value = _db.customerById(authUser.id);
        if (user.value != null) {
          CacheController().setter(key: CacheKeys.userId, value: authUser.id);
          CacheController().setter(key: CacheKeys.loggedIn, value: true);
          _db.fetchVehicles(user.value!.id);
          _db.fetchMyReviews(user.value!.id);
        } else {
          refreshProfile();
        }
      }
    }
  }

  Future<void> saveToken(String token) async {
    userToken.value = token;
    try {
      // Secure storage only: no plain copy in SharedPreferences (GAP-070).
      await CacheHelper.assignSecureData(key: CacheKeys.userToken.name, value: token);
      final uid = userId ?? AppAuth.user?.id;
      // On the backend that call registers push tokens, and this is the session's.
      if (uid != null && !Backend.on) {
        await _db.updateCustomerToken(uid, token);
      }
      await DioHelper.updateHeadersManually();
    } catch (e) {
      dev.log('[SessionService] saveToken error: $e');
    }
  }

  Future<void> clearToken() async {
    final uid = userId ?? AppAuth.user?.id;
    if (uid != null) {
      await _db.updateCustomerToken(uid, null);
    }
    userToken.value = null;
    try {
      await CacheHelper.clearCache(key: CacheKeys.userToken.name);
      await CacheController().setter(key: CacheKeys.userToken, value: null);
      await DioHelper.updateHeadersManually();
    } catch (e) {
      dev.log('[SessionService] clearToken error: $e');
    }
  }

  Future<void> ensureValidSession() async {
    // The backend's client renews its session with the first request that needs it.
    if (Backend.on) return;
    try {
      final session = SupabaseService.client.auth.currentSession;
      if (session != null && session.isExpired) {
        dev.log('[SessionService] Session is expired. Attempting token refresh...');
        try {
          final res = await SupabaseService.client.auth.refreshSession();
          if (res.session != null) {
            dev.log('[SessionService] Session token refreshed successfully.');
            await saveToken(res.session!.accessToken);
          }
        } catch (refreshErr) {
          // Offline at launch is not a reason to drop the session: Supabase
          // refreshes it again once the connection is back.
          if (ApiException.from(refreshErr) case final failure? when failure.isTransient) {
            dev.log('[SessionService] Token refresh postponed, no connection: $refreshErr');
            return;
          }
          dev.log('[SessionService] Token refresh failed ($refreshErr). Signing out expired session.');
          await signOut();
        }
      }
    } catch (e) {
      dev.log('[SessionService] ensureValidSession error: $e');
    }
  }

  Future<void> refreshProfile() async {
    final authUser = AppAuth.user;
    if (authUser == null) return;
    try {
      final res = await ApiCall.read<dynamic>(
        () => Backend.on
            ? Backend.api.get('/customer/me')
            : SupabaseService.client.from('customers').select().eq('user_id', authUser.id).maybeSingle(),
        tag: 'profile',
      );
      if (res != null) {
        final cust = CustomerModel.fromJson(Map<String, dynamic>.from(res as Map));
        final idx = _db.customers.indexWhere((c) => c.id == cust.id);
        if (idx != -1) {
          _db.customers[idx] = cust;
        } else {
          _db.customers.add(cust);
        }
        user.value = cust;
        await CacheController().setter(key: CacheKeys.userId, value: cust.id);
        await CacheController().setter(key: CacheKeys.loggedIn, value: true);

        // Ensure token is synced if active
        if (!Backend.on && userToken.value != null && cust.accessToken != userToken.value) {
          await _db.updateCustomerToken(cust.id, userToken.value);
        }
        await _db.fetchVehicles(cust.id);
        await _db.fetchMyReviews(cust.id);
      }
    } catch (e) {
      final errStr = e.toString();
      // ApiException.toString() keeps the PostgrestException text.
      if (!Backend.on && (errStr.contains('JWT expired') || errStr.contains('PGRST303'))) {
        dev.log('[SessionService] JWT expired during refreshProfile. Attempting recovery...');
        try {
          final res = await SupabaseService.client.auth.refreshSession();
          if (res.session != null) {
            await saveToken(res.session!.accessToken);
            return await refreshProfile();
          }
        } catch (refreshErr) {
          if (ApiException.from(refreshErr)?.isTransient ?? false) return;
          await signOut();
          return;
        }
      }
      dev.log('[SessionService] refreshProfile error: $e');
    }
  }

  Future<void> signIn(CustomerModel customer, {String? token}) async {
    user.value = customer;
    await CacheController().setter(key: CacheKeys.userId, value: customer.id);
    await CacheController().setter(key: CacheKeys.loggedIn, value: true);
    await CacheController().setter(key: CacheKeys.name, value: customer.name);
    await CacheController().setter(key: CacheKeys.mobile, value: customer.phone);

    final effectiveToken = token ??
        userToken.value ??
        AppAuth.accessToken;

    if (effectiveToken != null) {
      await saveToken(effectiveToken);
    }

    // Guests no longer keep favorites (they sign in first, GAP-037); drop the
    // id older versions stored.
    await CacheController().setter(key: CacheKeys.guestUserId, value: null);
    // Changes are followed from the sign-in on, not only after the next home refresh.
    if (Backend.on) _db.subscribeToCustomerOrders(customer.id);
    await _db.loadFavorites(customer.id);
    await _db.fetchVehicles(customer.id);
    await _db.fetchMyReviews(customer.id);
    // A language picked while signed out reaches the server now (GAP-036).
    syncLocale();
  }

  /// Puts the app language on the customer row, so pushes use it (GAP-036).
  Future<void> syncLocale([String? code]) async {
    final u = user.value;
    final lang = code ?? Get.locale?.languageCode ?? 'ar';
    if (u == null || u.locale == lang) return;
    await saveCustomerSettings({'locale': lang});
  }

  /// Saves the customer's own settings (locale, notify_reminders,
  /// notify_offers) on their row. False when it was not saved: offline, or a
  /// column the database does not have yet; the phone keeps its copy.
  Future<bool> saveCustomerSettings(Map<String, dynamic> changes) async {
    final u = user.value;
    if (u == null) return false;
    try {
      await _db.updateCustomerProfile(u.id, changes);
      final locale = changes['locale'];
      if (locale is String) u.locale = locale;
      final reminders = changes['notify_reminders'];
      if (reminders is bool) u.notifyReminders = reminders;
      final offers = changes['notify_offers'];
      if (offers is bool) u.notifyOffers = offers;
      return true;
    } catch (e) {
      dev.log('[SessionService] customer settings not saved: $e');
      return false;
    }
  }

  Future<void> signOut() async {
    // While still signed in, so this device stops getting the account's push.
    if (Get.isRegistered<NotificationService>()) {
      await NotificationService.to.unregisterDevice();
    }
    await clearToken();
    user.value = null;
    _db.favorites.clear();
    _db.vehicles.clear();
    await CacheController().logout();
    try {
      await AppAuth.signOut();
    } catch (e) {
      dev.log('[SessionService] Supabase sign-out error: $e');
    }
  }

  /// Manual area pick: drops the device position so the area centre is used.
  Future<void> setArea(String id) async {
    position.value = null;
    placeName.value = null;
    final a = _db.area(id);
    if (a != null) await _saveCountry(a.countryCode);
    await _saveArea(id);
  }

  /// Manual country pick: no area, the country's centre until one is picked.
  Future<void> setCountry(String code) async {
    position.value = null;
    placeName.value = null;
    await _saveArea('');
    await _saveCountry(code);
  }

  Future<void> _saveArea(String id) async {
    areaId.value = id;
    await CacheController().setter(key: CacheKeys.areaId, value: id);
  }

  Future<void> _saveCountry(String code) async {
    countryCode.value = code;
    await CacheController().setter(key: CacheKeys.countryCode, value: code);
  }

  /// Uses the device's real location: its country, and our nearest area when
  /// one is close enough, and the district and street for the header.
  Future<bool> locate({bool request = true}) async {
    final pos = await LocationService.current(request: request);
    if (pos == null) return false;
    position.value = pos;
    if (_db.areas.isEmpty) {
      once(_db.areas, (_) => _placePosition());
    } else {
      await _placePosition();
    }
    return true;
  }

  Future<void> _placePosition() async {
    final pos = position.value;
    if (pos == null) return;

    String? iso;
    String? address;
    try {
      await setLocaleIdentifier(FormatHelper.isAr ? 'ar' : 'en');
      final marks = await placemarkFromCoordinates(pos.latitude, pos.longitude);
      iso = marks.map((m) => m.isoCountryCode).where(_named).firstOrNull?.toUpperCase();
      address = addressOf(marks, ar: FormatHelper.isAr);
    } catch (e) {
      dev.log('[SessionService] reverse geocoding failed: $e');
    }

    double km(double? lat, double? lng) =>
        lat == null || lng == null ? double.infinity : FormatHelper.haversineKm(pos.latitude, pos.longitude, lat, lng);
    final placed = _db.areas.where((a) => a.placed && (iso == null || a.countryCode == iso)).toList()
      ..sort((a, b) => km(a.lat, a.lng).compareTo(km(b.lat, b.lng)));
    final nearest = placed.firstOrNull;
    final near = nearest != null && km(nearest.lat, nearest.lng) <= _areaRadiusKm;

    // Only the geocoder or one of our areas nearby tells the real country; a
    // guess from the nearest country centre is not enough to refuse a booking.
    final real = iso ?? (near ? nearest.countryCode : null);
    if (real != null) {
      deviceCountry.value = real;
      await CacheController().setter(key: CacheKeys.deviceCountry, value: real);
    }

    // Without the geocoder: the nearest country centre.
    iso = real ??
        (_db.countries.toList()..sort((a, b) => km(a.lat, a.lng).compareTo(km(b.lat, b.lng)))).firstOrNull?.code;

    if (iso != null) await _saveCountry(iso);
    await _saveArea(near ? nearest.id : '');
    placeName.value = address;
  }

  static bool _named(String? x) => x != null && x.trim().isNotEmpty;

  /// A plus code ("8GX5+2C") or "Unnamed Road" is not a name to show.
  static bool _readable(String? x) =>
      _named(x) &&
      !x!.contains('+') &&
      !RegExp(r'unnamed', caseSensitive: false).hasMatch(x) &&
      !RegExp(r'^\d+$').hasMatch(x.trim());

  /// "District, street" from the geocoder's placemarks, e.g. "المعادي، شارع 9".
  @visibleForTesting
  static String? addressOf(List<Placemark> marks, {required bool ar}) {
    String? first(String? Function(Placemark) f) => marks.map(f).where(_readable).firstOrNull?.trim();
    final region = first((m) => m.subLocality) ??
        first((m) => m.locality) ??
        first((m) => m.subAdministrativeArea) ??
        first((m) => m.administrativeArea);
    final street = first((m) => m.thoroughfare) ?? first((m) => m.street);
    final parts = <String>[if (region != null) region, if (street != null && street != region) street];
    return parts.isEmpty ? null : parts.join(ar ? '، ' : ', ');
  }

  void rememberReturn(String route, {dynamic arguments, void Function()? action}) {
    returnRoute = route;
    returnArguments = arguments;
    pendingAction = action;
  }

  void clearReturn() {
    returnRoute = null;
    returnArguments = null;
    pendingAction = null;
  }
}
