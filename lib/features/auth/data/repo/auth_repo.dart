import 'dart:async';
import 'dart:convert';
import 'dart:developer' as dev;

import 'package:crypto/crypto.dart';
import 'package:get/get.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:sign_in_with_apple/sign_in_with_apple.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:url_launcher/url_launcher.dart' show closeInAppWebView;

import '../../../../commons/models/customer_model.dart';
import '../../../../core/backend/app_auth.dart';
import '../../../../core/backend/backend.dart';
import '../../../../core/backend/backend_client.dart';
import '../../../../core/backend/backend_session.dart';
import '../../../../core/constance/supabase_constants.dart';
import '../../../../core/network/api_call.dart';
import '../../../../core/services/washup_db_service.dart';
import '../../../../core/services/supabase_service.dart';

/// The phone number is already linked to a different account (sync_customer_profile).
class PhoneInUseException implements Exception {}

/// The account still has an open booking (delete_my_account).
class ActiveBookingException implements Exception {}

/// The login also belongs to a wash staff member or an admin, so it cannot be deleted from the app (GAP-061).
class StaffAccountException implements Exception {}

class AuthRepo {
  SupabaseClient get _client => SupabaseService.client;

  WashUpDbService get _db => Get.find<WashUpDbService>();

  /// The last [sendOtp] / [verifyOtp] failed on the connection, not on the
  /// code, so it should not count as a wrong attempt.
  bool lastFailureWasNetwork = false;

  /// Send a phone OTP via Supabase Auth.
  /// Phone must be in E.164 format, e.g. +201001234567
  Future<String?> sendOtp(String e164Phone) async {
    lastFailureWasNetwork = false;
    try {
      await ApiCall.write(
        () => Backend.on ? Backend.api.sendCode(e164Phone) : _client.auth.signInWithOtp(phone: e164Phone),
        tag: 'sendOtp',
      );
      return null; // success
    } on AuthException catch (e) {
      dev.log('[AuthRepo] sendOtp error: ${e.message} (status: ${e.statusCode})');
      return mapAuthError(e);
    } catch (e) {
      dev.log('[AuthRepo] sendOtp unexpected error: $e');
      return mapAuthError(e);
    }
  }

  /// Verify the OTP code the user entered.
  /// Returns null on success, or an error key on failure.
  Future<String?> verifyOtp(String e164Phone, String code) async {
    lastFailureWasNetwork = false;
    try {
      if (Backend.on) {
        await ApiCall.write(() => Backend.api.verifyCode(e164Phone, code), tag: 'verifyOtp');
        return null;
      }
      final response = await ApiCall.write(
        () => _client.auth.verifyOTP(
          phone: e164Phone,
          token: code,
          type: OtpType.sms,
        ),
        tag: 'verifyOtp',
      );
      if (response.session == null) {
        return 'otp.invalid'.tr;
      }
      return null; // success — session is now active
    } on AuthException catch (e) {
      dev.log('[AuthRepo] verifyOtp error: ${e.message}');
      return mapAuthError(e, isVerify: true);
    } catch (e) {
      dev.log('[AuthRepo] verifyOtp unexpected error: $e');
      return mapAuthError(e, isVerify: true);
    }
  }

  /// GAP-067: a Google/Apple account proves the phone number it claims before
  /// the customer profile uses it. Sends a code to [e164Phone] to attach it to
  /// the signed-in account (Supabase phone change). Returns null on success or
  /// the error text; throws [PhoneInUseException] when another account already
  /// owns the number.
  Future<String?> requestPhoneChange(String e164Phone) async {
    lastFailureWasNetwork = false;
    try {
      await ApiCall.write<dynamic>(
        () => Backend.on
            ? Backend.api.post('/customer/me/phone', body: {'phone': e164Phone})
            : _client.auth.updateUser(UserAttributes(phone: e164Phone)),
        tag: 'requestPhoneChange',
      );
      return null;
    } on AuthException catch (e) {
      dev.log('[AuthRepo] requestPhoneChange error: ${e.message} (code: ${e.code})');
      if (isPhoneTaken(e)) throw PhoneInUseException();
      return mapAuthError(e);
    } catch (e) {
      dev.log('[AuthRepo] requestPhoneChange unexpected error: $e');
      if (e is BackendRefusal && e.message == 'phone_in_use') throw PhoneInUseException();
      return mapAuthError(e);
    }
  }

  /// Checks the code [requestPhoneChange] sent; the account's phone is then
  /// confirmed. Returns null on success, or an error text.
  Future<String?> verifyPhoneChange(String e164Phone, String code) async {
    lastFailureWasNetwork = false;
    try {
      await ApiCall.write<dynamic>(
        () => Backend.on
            ? Backend.api.confirmPhone(e164Phone, code)
            : _client.auth.verifyOTP(phone: e164Phone, token: code, type: OtpType.phoneChange),
        tag: 'verifyPhoneChange',
      );
      return null;
    } on AuthException catch (e) {
      dev.log('[AuthRepo] verifyPhoneChange error: ${e.message}');
      return mapAuthError(e, isVerify: true);
    } catch (e) {
      dev.log('[AuthRepo] verifyPhoneChange unexpected error: $e');
      return mapAuthError(e, isVerify: true);
    }
  }

  /// Supabase refuses a phone change to a number another account has.
  static bool isPhoneTaken(AuthException e) {
    final code = (e.code ?? '').toLowerCase();
    final msg = e.message.toLowerCase();
    return code == 'phone_exists' || (msg.contains('phone') && (msg.contains('already') || msg.contains('registered')));
  }

  /// Whether [user]'s confirmed phone is [e164Phone] (Auth stores it without "+").
  static bool hasConfirmedPhone(User user, String e164Phone) {
    String digits(String s) => s.replaceAll(RegExp(r'\D'), '');
    final phone = user.phone ?? '';
    return phone.isNotEmpty && user.phoneConfirmedAt != null && digits(phone) == digits(e164Phone);
  }

  /// Map raw backend exceptions (Twilio 20003, sms_send_failed, network errors)
  /// to clean, user-friendly localized messages without exposing internal URLs or technical errors.
  String mapAuthError(dynamic error, {bool isVerify = false}) {
    final failure = error is Object ? ApiException.from(error) : null;
    if (failure != null) {
      lastFailureWasNetwork = true;
      // Auth answered 5xx to a send: the code could not be delivered (the
      // WhatsApp hook failed), which "service unavailable" would hide.
      if (!isVerify && failure.type == ApiErrorType.server) return 'login.sms_error'.tr;
      return failure.message;
    }

    if (error is BackendRefusal) {
      return switch (error.message) {
        'code_wrong' => 'otp.invalid'.tr,
        'code_expired' => 'otp.expired'.tr,
        'too_many_requests' => 'login.rate_limit'.tr,
        'country_not_served' => 'login.countryNotServed'.tr,
        'phone_in_use' => 'auth.phoneInUse'.tr,
        'account_suspended' => 'book.suspended'.tr,
        _ => isVerify ? 'otp.error'.tr : 'login.sms_error'.tr,
      };
    }

    if (error is AuthException) {
      final msg = error.message.toLowerCase();
      final code = (error.statusCode ?? '').toLowerCase();

      // Twilio / SMS provider failures (e.g. 20003, sms_send_failed, invalid credentials)
      if (msg.contains('twilio') ||
          msg.contains('20003') ||
          msg.contains('sms_send_failed') ||
          msg.contains('provider') ||
          msg.contains('otp to provider') ||
          msg.contains('invalid username')) {
        return 'login.sms_error'.tr;
      }

      // Rate limiting / Too many requests
      if (msg.contains('rate limit') ||
          msg.contains('too many') ||
          msg.contains('over_sms_send_rate_limit')) {
        return 'login.rate_limit'.tr;
      }

      // Expired OTP
      if (msg.contains('expired')) {
        return 'otp.expired'.tr;
      }

      // Invalid token or code
      if (msg.contains('token') ||
          msg.contains('invalid') ||
          msg.contains('incorrect') ||
          msg.contains('wrong') ||
          (code == '400' && isVerify)) {
        return 'otp.invalid'.tr;
      }

      if (isVerify) {
        return 'otp.invalid'.tr;
      }
      return 'login.sms_error'.tr;
    }

    final str = error.toString().toLowerCase();
    if (str.contains('socketexception') ||
        str.contains('network') ||
        str.contains('connection') ||
        str.contains('failed host lookup') ||
        str.contains('clientexception')) {
      return 'offline.action'.tr;
    }

    return isVerify ? 'otp.error'.tr : 'login.sms_error'.tr;
  }

  /// Find an existing customer in the local DB or Supabase by phone number.
  /// Throws [ApiException] when the lookup could not reach the server, so a
  /// lost connection is not mistaken for "no such customer".
  Future<CustomerModel?> findCustomerByPhone(String phone) async {
    final cleanPhone = phone.replaceAll(' ', '');
    final local = _db.customers.firstWhereOrNull(
      (c) => c.phone == cleanPhone || c.phone == phone,
    );
    if (local != null) return local;
    // The backend already joined the account to the customer with this number when the code was confirmed.
    if (Backend.on) return null;
    try {
      final res = await ApiCall.read(
        () => _client.from('customers').select().eq('phone', cleanPhone).maybeSingle(),
        tag: 'customer by phone',
      );
      if (res != null) {
        final cust = CustomerModel.fromJson(Map<String, dynamic>.from(res));
        _db.customers.add(cust);
        return cust;
      }
    } on ApiException {
      rethrow;
    } catch (e) {
      dev.log('[AuthRepo] findCustomerByPhone error: $e');
    }
    return null;
  }

  /// Find an existing customer by their Supabase auth UID.
  /// Throws [ApiException] when the lookup could not reach the server.
  Future<CustomerModel?> findCustomerByAuthId(String authId) async {
    final local = _db.customers.firstWhereOrNull(
      (c) => c.userId == authId || c.id == authId,
    );
    if (local != null) return local;
    try {
      final res = await ApiCall.read<dynamic>(
        () => Backend.on
            ? Backend.api.get('/customer/me')
            : _client.from('customers').select().eq('user_id', authId).maybeSingle(),
        tag: 'customer by auth id',
      );
      if (res != null) {
        final cust = CustomerModel.fromJson(Map<String, dynamic>.from(res as Map));
        _db.customers.add(cust);
        return cust;
      }
    } on ApiException {
      rethrow;
    } catch (e) {
      dev.log('[AuthRepo] findCustomerByAuthId error: $e');
    }
    return null;
  }

  /// Atomically sync/find/create customer profile using Postgres RPC.
  /// The server links an existing customer only through the OTP-verified phone.
  /// Throws [PhoneInUseException] when the number belongs to another account,
  /// [ApiException] when the server could not be reached.
  Future<CustomerModel?> syncProfile({
    required String phone,
    String? name,
    String? locale,
    String? token,
  }) async {
    try {
      final cleanPhone = phone.replaceAll(' ', '');
      final effectiveToken = token ?? AppAuth.accessToken;
      final res = await ApiCall.write<dynamic>(
        () => Backend.on ? _backendProfile(name: name, locale: locale) : _client.rpc('sync_customer_profile', params: {
          'p_phone': cleanPhone,
          if (name != null) 'p_name': name.trim(),
          'p_locale': locale ?? (Get.locale?.languageCode ?? 'ar'),
        }),
        tag: 'sync_customer_profile',
      );
      if (res != null) {
        final map = Map<String, dynamic>.from(res as Map);
        final cust = CustomerModel.fromJson(map);
        cust.accessToken = effectiveToken;
        cust.tokenUpdatedAt = effectiveToken != null ? DateTime.now() : null;

        final idx = _db.customers.indexWhere((c) => c.id == cust.id || (cust.userId != null && c.userId == cust.userId));
        if (idx != -1) {
          _db.customers[idx] = cust;
        } else {
          _db.customers.add(cust);
        }
        return cust;
      }
    } on PostgrestException catch (e) {
      dev.log('[AuthRepo] syncProfile refused: ${e.message}');
      if (e.message == 'phone_in_use') throw PhoneInUseException();
    } on ApiException {
      rethrow;
    } catch (e) {
      dev.log('[AuthRepo] syncProfile error: $e');
    }
    return null;
  }

  /// The backend knows the confirmed phone and links an existing customer by itself: without a name this only reads the
  /// profile, with one it creates or renames it.
  static Future<dynamic> _backendProfile({String? name, String? locale}) => name == null
      ? Backend.api.get('/customer/me')
      : Backend.api.patch('/customer/me', {
          'name': name.trim(),
          'locale': (locale ?? Get.locale?.languageCode) == 'en' ? 'en' : 'ar',
        });

  /// Register a new customer through sync_customer_profile (the only way to
  /// create one). Throws [PhoneInUseException] or [StateError] on failure,
  /// never returns a local-only customer.
  Future<CustomerModel> register(
      String authId, String phone, String name, {String? token}) async {
    final synced = await syncProfile(
      phone: phone.replaceAll(' ', ''),
      name: name,
      token: token ?? AppAuth.accessToken,
    );
    if (synced == null) {
      throw StateError('sync_customer_profile returned no customer for $authId');
    }
    return synced;
  }

  /// Sign out of Supabase Auth.
  Future<void> signOut() async {
    try {
      await AppAuth.signOut();
    } catch (e) {
      dev.log('[AuthRepo] signOut error: $e');
    }
  }

  /// Native Google Sign-In needs a web client ID everywhere, and on iOS also
  /// an iOS client ID (plus its reversed URL scheme in Info.plist).
  bool get canUseNativeGoogle =>
      SupabaseConstants.googleWebClientId.isNotEmpty &&
      (!GetPlatform.isIOS || SupabaseConstants.googleIosClientId.isNotEmpty);

  /// Native in-app Google Sign-In with bottom sheet account picker dialog.
  /// Does NOT open external Chrome browser.
  Future<AuthResponse?> signInWithGoogleNative({String? webClientId}) async {
    final effectiveServerClientId = webClientId ??
        (SupabaseConstants.googleWebClientId.isNotEmpty
            ? SupabaseConstants.googleWebClientId
            : null);

    // iOS needs its own iOS client ID: any other ID makes the Google SDK raise a
    // native exception (missing URL scheme) that kills the app. Android ignores
    // clientId when serverClientId is set, and identifies the app by package + SHA-1.
    final effectiveClientId = GetPlatform.isIOS && SupabaseConstants.googleIosClientId.isNotEmpty
        ? SupabaseConstants.googleIosClientId
        : null;

    final googleSignIn = GoogleSignIn(
      clientId: effectiveClientId,
      serverClientId: effectiveServerClientId,
    );

    // Sign out first so the native account picker dialog appears every time
    try {
      await googleSignIn.signOut().timeout(const Duration(seconds: 5));
    } catch (_) {}

    // No timeout on signIn: the account picker waits for the user.
    final googleUser = await googleSignIn.signIn();
    if (googleUser == null) {
      // User canceled or dismissed the popup dialog
      return null;
    }

    final googleAuth = await googleUser.authentication.timeout(_googleStepTimeout);
    final idToken = googleAuth.idToken;
    final accessToken = googleAuth.accessToken;

    if (idToken == null) {
      dev.log('[AuthRepo] idToken is null. Check if googleWebClientId is configured.');
      // Logged only: the screen shows the translated login.google_failed (GAP-071).
      throw const AuthException('Google returned no ID token; check the web client ID.');
    }

    if (Backend.on) return _response(await Backend.api.signInWithGoogle(idToken).timeout(_googleStepTimeout));

    // Supabase rejects the token unless the Google provider lists this
    // platform's client ID and, on iOS, skips the nonce check (the Google iOS
    // SDK embeds a nonce it never exposes).
    final res = await _client.auth
        .signInWithIdToken(
          provider: OAuthProvider.google,
          idToken: idToken,
          accessToken: accessToken,
        )
        .timeout(_googleStepTimeout);
    return res;
  }

  static AuthResponse _response(BackendLogin login) => AuthResponse(session: login.session, user: login.user);

  static const _googleStepTimeout = Duration(seconds: 20);

  /// One listener for the browser flow, however many times the user retries.
  static StreamSubscription<AuthState>? _oauthSub;

  /// In-app browser view OAuth fallback (opens in-app modal instead of separate Chrome app).
  /// Requires washup://login-callback in Supabase Auth -> URL Configuration -> Redirect URLs.
  Future<bool> signInWithGoogleInAppBrowser() async {
    // The backend takes only the token of the native sign-in.
    if (Backend.on) return false;
    // supabase_flutter signs in from the washup://login-callback link but leaves
    // the in-app Safari sheet open on iOS, so close it once the session arrives.
    if (GetPlatform.isIOS) {
      // A sheet left open by an earlier attempt blocks the new one from showing.
      try {
        await closeInAppWebView();
      } catch (_) {}
      await _oauthSub?.cancel();
      final sub = _client.auth.onAuthStateChange.listen((state) {
        if (state.event == AuthChangeEvent.signedIn) {
          closeInAppWebView();
          _oauthSub?.cancel();
          _oauthSub = null;
        }
      });
      _oauthSub = sub;
      Future.delayed(const Duration(minutes: 10), () {
        sub.cancel();
        if (identical(_oauthSub, sub)) _oauthSub = null;
      });
    }
    try {
      // No timeout: on iOS the call only returns once the sheet's first page
      // loads or the user closes it.
      final res = await _client.auth.signInWithOAuth(
        OAuthProvider.google,
        redirectTo: 'washup://login-callback',
        authScreenLaunchMode: LaunchMode.inAppBrowserView,
        // Without this Google silently reuses the account signed in to Safari,
        // which may not be the one the user just picked.
        queryParams: const {'prompt': 'select_account'},
      );
      // When Google redirects straight back to washup:// the in-app sheet
      // reports "failed to load" although sign-in goes on through the link,
      // so on iOS only an exception means the browser could not start.
      return GetPlatform.isIOS || res;
    } on AuthException catch (e) {
      dev.log('[AuthRepo] signInWithGoogleInAppBrowser AuthException: ${e.message}');
      return false;
    } catch (e) {
      dev.log('[AuthRepo] signInWithGoogleInAppBrowser unexpected error: $e');
      return false;
    }
  }

  /// Native Sign in with Apple (iOS). Returns null when the user cancels.
  /// Apple shares the name only on the first sign-in, so it is saved to the
  /// user metadata for the profile setup page to pick up.
  /// Requires the Apple provider in Supabase Auth with the app bundle ID as a client ID.
  Future<AuthResponse?> signInWithApple() async {
    final rawNonce = Backend.on ? newKey() + newKey() : _client.auth.generateRawNonce();
    final hashedNonce = sha256.convert(utf8.encode(rawNonce)).toString();

    final AuthorizationCredentialAppleID credential;
    try {
      credential = await SignInWithApple.getAppleIDCredential(
        scopes: [AppleIDAuthorizationScopes.email, AppleIDAuthorizationScopes.fullName],
        nonce: hashedNonce,
      );
    } on SignInWithAppleAuthorizationException catch (e) {
      if (e.code == AuthorizationErrorCode.canceled) return null;
      rethrow;
    }

    final idToken = credential.identityToken;
    if (idToken == null) {
      throw const AuthException('Apple returned no identity token');
    }

    final fullName = [credential.givenName, credential.familyName]
        .whereType<String>()
        .where((p) => p.trim().isNotEmpty)
        .join(' ');
    if (Backend.on) {
      return _response(await Backend.api.signInWithApple(
        idToken: idToken,
        nonce: rawNonce,
        authorizationCode: credential.authorizationCode,
        name: fullName.isEmpty ? null : fullName,
      ));
    }

    final res = await _client.auth.signInWithIdToken(
      provider: OAuthProvider.apple,
      idToken: idToken,
      nonce: rawNonce,
    );

    if (fullName.isEmpty) return res;
    try {
      final updated = await _client.auth.updateUser(UserAttributes(data: {'full_name': fullName}));
      return AuthResponse(session: _client.auth.currentSession ?? res.session, user: updated.user ?? res.user);
    } catch (e) {
      dev.log('[AuthRepo] saving Apple name failed: $e');
      return res;
    }
  }

  /// Permanently delete the signed-in account (customer profile, cars,
  /// favorites, reviews and the auth user) through the delete_my_account RPC.
  /// Throws [ActiveBookingException] while a booking is still open, [StaffAccountException] when the login is also
  /// a wash staff / admin account, and
  /// [ApiException] when the server could not be reached.
  Future<void> deleteAccount() async {
    try {
      await ApiCall.write<dynamic>(
        () => Backend.on ? Backend.api.delete('/customer/me') : _client.rpc('delete_my_account'),
        tag: 'delete_my_account',
      );
      if (Backend.on) await Backend.session.end();
    } on PostgrestException catch (e) {
      dev.log('[AuthRepo] deleteAccount refused: ${e.message}');
      if (e.message == 'active_booking') throw ActiveBookingException();
      if (e.message == 'staff_account') throw StaffAccountException();
      rethrow;
    }
  }

  /// Get the current auth user (if any).
  User? get currentAuthUser => AppAuth.user;

  /// Get the current auth session access token (if any).
  String? get currentSessionToken => AppAuth.accessToken;
}
