import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../../commons/models/customer_model.dart';
import '../../../../core/backend/backend.dart';
import '../../../../core/enums/enums.dart';
import '../../../../core/helpers/auth_guard.dart';
import '../../../../core/helpers/phone_helper.dart';
import '../../../../core/network/api_call.dart';
import '../../../../core/routing/app_routes.dart';
import '../../../../core/services/session_service.dart';
import '../../../../core/utils/utils.dart';
import '../../data/repo/auth_repo.dart';

class AuthController extends GetxController {
  final _repo = AuthRepo();

  final phoneController = TextEditingController(text: '');
  final nameController = TextEditingController();
  final otpController = TextEditingController();

  final country = PhoneHelper.defaultCountry.obs;
  final phoneError = RxnString();

  /// The number a Google/Apple sign-up tried to claim that already has an
  /// account: the setup page then offers to sign in with that number instead.
  final phoneInUse = RxnString();
  final otpError = RxnString();
  final nameError = RxnString();
  final sending = false.obs;
  final verifying = false.obs;
  final saving = false.obs;
  final googleSigningIn = false.obs;
  final appleSigningIn = false.obs;
  final resendIn = 0.obs;
  final lockedFor = 0.obs;

  /// Pretty-formatted phone e.g. "+20 100 123 4567"
  String phone = '';

  /// E.164 phone number e.g. "+201001234567" (for Supabase Auth)
  String _e164Phone = '';

  int _attempts = 0;
  Timer? _timer;

  /// The code was accepted but the profile lookup after it failed on the
  /// connection; verifying again only redoes the lookup (the code is used up).
  bool _otpVerified = false;

  /// The OTP page is confirming the phone of a Google/Apple sign-up (a Supabase
  /// phone change), not signing in by phone (GAP-067).
  bool _verifyingSocialPhone = false;
  bool get verifyingSocialPhone => _verifyingSocialPhone;

  /// The name typed on the profile setup page, kept for after the code.
  String? _pendingName;

  SessionService get _session => Get.find<SessionService>();

  /// Initiate native in-app Google Sign-In popup without opening Chrome app
  Future<void> signInWithGoogle() async {
    if (googleSigningIn.value || appleSigningIn.value || sending.value) return;
    googleSigningIn.value = true;
    try {
      AuthResponse? res;
      if (_repo.canUseNativeGoogle) {
        try {
          res = await _repo.signInWithGoogleNative();
          if (res == null) {
            // User intentionally dismissed or canceled the popup dialog
            return;
          }
        } on PlatformException catch (e) {
          // iOS reports a dismissed picker as an error, not as a null account.
          if (e.code == 'sign_in_canceled') return;
          debugPrint('[AuthController] Native Google sign-in failed, trying browser fallback: $e');
        } catch (nativeError) {
          debugPrint('[AuthController] Native Google sign-in failed, trying browser fallback: $nativeError');
        }
      }

      // Only a failed Google/Supabase handshake falls back to the browser: once
      // the session exists, a later failure must not start a second sign-in.
      if (res != null) {
        await _handleSuccessfulAuth(res);
        return;
      }

      // Fallback: in-app browser view
      final started = await _repo.signInWithGoogleInAppBrowser();
      if (!started) {
        Utils.getSnakBar(message: 'login.google_failed'.tr, type: TosterTypes.failed);
      }
    } on ApiException catch (e) {
      // Signed in, but the profile lookup lost the connection: say so, not "Google failed".
      Utils.getSnakBar(message: e.message, type: TosterTypes.failed);
    } on AuthException catch (e) {
      // Not an OTP failure: show the Google message, keep the raw cause in the log.
      debugPrint('[AuthController] signInWithGoogle AuthException: ${e.message} (status: ${e.statusCode}, code: ${e.code})');
      Utils.getSnakBar(message: 'login.google_failed'.tr, type: TosterTypes.failed);
    } catch (e) {
      debugPrint('[AuthController] signInWithGoogle unexpected error: $e');
      Utils.getSnakBar(message: 'login.google_failed'.tr, type: TosterTypes.failed);
    } finally {
      googleSigningIn.value = false;
    }
  }

  /// App Review guideline 4: after Sign in with Apple the app must not ask for
  /// a name or email, Apple already provides them. Profile setup only asks
  /// such a user for the phone number the wash needs.
  bool get signedInWithApple => isAppleUser(_repo.currentAuthUser?.appMetadata);

  static bool isAppleUser(Map<String, dynamic>? appMetadata) {
    if (appMetadata == null) return false;
    final providers = appMetadata['providers'];
    return appMetadata['provider'] == 'apple' || (providers is List && providers.contains('apple'));
  }

  /// Native Sign in with Apple (shown on iOS only).
  Future<void> signInWithApple() async {
    if (appleSigningIn.value || googleSigningIn.value || sending.value) return;
    appleSigningIn.value = true;
    try {
      final res = await _repo.signInWithApple();
      if (res == null) return; // User canceled the Apple sheet
      await _handleSuccessfulAuth(res);
    } on ApiException catch (e) {
      Utils.getSnakBar(message: e.message, type: TosterTypes.failed);
    } catch (e) {
      debugPrint('[AuthController] signInWithApple failed: $e');
      Utils.getSnakBar(message: 'login.apple_failed'.tr, type: TosterTypes.failed);
    } finally {
      appleSigningIn.value = false;
    }
  }

  Future<void> _handleSuccessfulAuth(AuthResponse res) async {
    final authUser = res.user ?? _repo.currentAuthUser;
    if (authUser == null) {
      Utils.getSnakBar(message: 'login.google_failed'.tr, type: TosterTypes.failed);
      return;
    }

    final token = res.session?.accessToken ?? _repo.currentSessionToken;
    if (token != null) {
      await _session.saveToken(token);
    }

    var existing = await _repo.findCustomerByAuthId(authUser.id);
    if (existing == null && authUser.phone != null && authUser.phone!.isNotEmpty) {
      existing = await _repo.findCustomerByPhone(authUser.phone!);
    }

    // SessionService also reacts to the sign-in and may have moved on already;
    // navigating again would push a second profile setup page.
    if (Get.currentRoute != Routes.loginRoute && Get.currentRoute != Routes.otpRoute) return;

    if (existing != null) {
      await _session.signIn(existing, token: token);
      Utils.getSnakBar(message: 'otp.success'.tr, type: TosterTypes.sucsses);
      AuthGuard.completeLogin();
    } else {
      nameController.clear();
      final gName = authUser.userMetadata?['full_name'] ??
          authUser.userMetadata?['name'] ??
          '';
      if (gName.toString().isNotEmpty) {
        nameController.text = gName.toString();
      }
      if (authUser.phone != null && authUser.phone!.isNotEmpty) {
        phone = authUser.phone!;
        phoneController.text = authUser.phone!;
      }
      // Nothing left to ask an Apple user who already has a verified phone.
      if (signedInWithApple && phone.isNotEmpty) {
        await saveName();
        return;
      }
      Get.toNamed(Routes.profileSetupRoute);
    }
  }

  /// Parse the input to a pretty phone and E.164 format, then send OTP.
  Future<void> sendCode() async {
    final rawInput = phoneController.text.trim();
    if (rawInput.isEmpty) {
      phoneError.value = null;
      Utils.getSnakBar(message: 'login.bad'.trParams({'example': country.value.exampleLtr}), type: TosterTypes.failed);
      return;
    }

    final parsed = PhoneHelper.parse(rawInput, country.value);
    if (parsed == null) {
      phoneError.value = null;
      Utils.getSnakBar(
        message: 'login.bad'.trParams({'example': country.value.exampleLtr}),
        type: TosterTypes.failed,
      );
      return;
    }

    phoneError.value = null;
    country.value = parsed.country;
    phone = parsed.pretty;
    _e164Phone = parsed.e164;
    _verifyingSocialPhone = false;

    sending.value = true;
    final error = await _repo.sendOtp(_e164Phone);
    sending.value = false;

    if (error != null) {
      phoneError.value = null; // Do not expose backend error inline
      Utils.getSnakBar(message: error, type: TosterTypes.failed);
      return;
    }

    otpError.value = null;
    otpController.clear();
    _otpVerified = false;
    _startTimer(resend: _resendAfter);
    Get.toNamed(Routes.otpRoute);
    Utils.getSnakBar(
      message: 'otp.sent'.trParams({'phone': '\u2066$phone\u2069'}),
      type: TosterTypes.sucsses,
    );
  }

  /// The backend sends one code a minute to a number.
  static int get _resendAfter => Backend.on ? 60 : 30;

  void _startTimer({int resend = 0, int lock = 0}) {
    if (resend > 0) resendIn.value = resend;
    if (lock > 0) lockedFor.value = lock;
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 1), (t) {
      if (resendIn.value > 0) resendIn.value--;
      if (lockedFor.value > 0) lockedFor.value--;
      if (resendIn.value == 0 && lockedFor.value == 0) t.cancel();
    });
  }

  Future<void> resend() async {
    if (resendIn.value > 0 || lockedFor.value > 0) return;
    sending.value = true;
    String? error;
    try {
      error = _verifyingSocialPhone ? await _repo.requestPhoneChange(_e164Phone) : await _repo.sendOtp(_e164Phone);
    } on PhoneInUseException {
      error = 'auth.phoneInUse'.tr;
    }
    sending.value = false;

    if (error != null) {
      Utils.getSnakBar(message: error, type: TosterTypes.failed);
      return;
    }
    _otpVerified = false;
    _startTimer(resend: _resendAfter);
    Utils.getSnakBar(
      message: 'otp.sent'.trParams({'phone': '\u2066$phone\u2069'}),
      type: TosterTypes.sucsses,
    );
  }

  void changeNumber() => Get.back();

  Future<void> verify() async {
    if (lockedFor.value > 0) {
      otpError.value = null;
      Utils.getSnakBar(message: 'otp.locked'.tr, type: TosterTypes.warning);
      return;
    }
    final code = otpController.text.trim();
    if (code.length != 6) {
      otpError.value = null;
      Utils.getSnakBar(message: 'otp.invalid'.tr, type: TosterTypes.warning);
      return;
    }

    verifying.value = true;
    otpError.value = null;
    final error = _otpVerified
        ? null
        : _verifyingSocialPhone
            ? await _repo.verifyPhoneChange(_e164Phone, code)
            : await _repo.verifyOtp(_e164Phone, code);
    verifying.value = false;

    if (error != null) {
      // A lost connection is not a wrong code.
      if (!_repo.lastFailureWasNetwork) _attempts++;
      if (_attempts >= 5) {
        _attempts = 0;
        _startTimer(lock: 60);
        otpError.value = null;
        Utils.getSnakBar(message: 'otp.locked'.tr, type: TosterTypes.warning);
        return;
      }
      otpError.value = null;
      Utils.getSnakBar(message: error, type: TosterTypes.failed);
      return;
    }

    // OTP verified — Supabase session is now active.
    // Check if we have an existing customer record (or link seeded customer).
    final authUser = _repo.currentAuthUser;
    if (authUser == null) {
      otpError.value = null;
      Utils.getSnakBar(message: 'otp.error'.tr, type: TosterTypes.failed);
      return;
    }

    // A Google/Apple sign-up that just proved its phone: create the profile.
    if (_verifyingSocialPhone) {
      _otpVerified = true;
      await _register(authUser, _e164Phone, _pendingName ?? nameController.text.trim());
      return;
    }

    final token = _repo.currentSessionToken;
    // Try atomic profile sync first (links an unlinked customer with the verified phone)
    _otpVerified = true;
    CustomerModel? existing;
    try {
      existing = await _repo.syncProfile(phone: _e164Phone, token: token);
      existing ??= await _repo.findCustomerByAuthId(authUser.id);
      existing ??= await _repo.findCustomerByPhone(_e164Phone);
    } on PhoneInUseException {
      Utils.getSnakBar(message: 'auth.phoneInUse'.tr, type: TosterTypes.failed);
      return;
    } on ApiException catch (e) {
      // Not "no profile": without this the user would be sent to profile setup.
      Utils.getSnakBar(message: e.message, type: TosterTypes.failed);
      return;
    }

    if (existing == null) {
      // New user — go to profile setup to collect their name
      nameController.clear();
      nameError.value = null;
      Get.toNamed(Routes.profileSetupRoute);
      return;
    }

    // Existing user — sign in with active session token
    if (token != null) {
      await _session.saveToken(token);
    }
    await _session.signIn(existing, token: token);
    Utils.getSnakBar(
        message: 'otp.success'.tr, type: TosterTypes.sucsses);
    AuthGuard.completeLogin();
  }

  /// Leaves the Google/Apple session that cannot own [phoneInUse] and sends a
  /// login code to that number, which signs in to its existing account.
  Future<void> signInWithTakenPhone() async {
    final number = phoneInUse.value;
    if (number == null) return;
    phoneInUse.value = null;
    await _repo.signOut();
    phoneController.text = number;
    // Back to the login page the setup page was opened from, or onto it.
    if (Get.previousRoute == Routes.loginRoute) {
      Get.back();
    } else {
      Get.offNamed(Routes.loginRoute);
    }
    await sendCode();
  }

  Future<void> saveName() async {
    final authUser = _repo.currentAuthUser;
    if (authUser == null) {
      nameError.value = null;
      Utils.getSnakBar(message: 'otp.error'.tr, type: TosterTypes.failed);
      return;
    }

    // Back from the code page without the code: what the number field says now counts, and it may be empty.
    if (_verifyingSocialPhone) {
      _verifyingSocialPhone = false;
      _e164Phone = '';
      phone = '';
    }

    var name = nameController.text.trim();
    if (signedInWithApple && name.length < 2) {
      // Read here, not on navigation: SessionService can open this page before
      // the name Apple shared reaches the user metadata. Apple shares it on the
      // first sign-in only, so the customer can still end up with the default
      // and change it from their profile.
      final appleName = authUser.userMetadata?['full_name']?.toString().trim() ?? '';
      name = appleName.length >= 2 ? appleName : 'profile.defaultName'.tr;
    }
    if (name.length < 2) {
      nameError.value = null;
      Utils.getSnakBar(message: 'profile.nameErr'.tr, type: TosterTypes.warning);
      return;
    }

    var effectivePhone = _e164Phone.isNotEmpty
        ? _e164Phone
        : (authUser.phone ?? phone.replaceAll(' ', ''));

    // The number is optional after Google/Apple: WhatsApp codes are not
    // connected, so a number typed here is saved as is (unverified, never
    // linked to another customer by sync_customer_profile), and none at all
    // creates the customer without one.
    if (effectivePhone.isEmpty) {
      final input = phoneController.text.trim();
      if (input.isNotEmpty) {
        final parsed = PhoneHelper.parse(input, country.value);
        if (parsed == null) {
          phoneError.value = null;
          Utils.getSnakBar(
            message: 'login.bad'.trParams({'example': country.value.exampleLtr}),
            type: TosterTypes.warning,
          );
          return;
        }
        country.value = parsed.country;
        effectivePhone = parsed.e164;
      }
    }

    // The backend keeps only a number its owner confirmed. It can send codes, so one typed here is confirmed first;
    // leaving the field empty still finishes the profile without a number.
    if (Backend.on && effectivePhone.isNotEmpty && !AuthRepo.hasConfirmedPhone(authUser, effectivePhone)) {
      await _confirmPhone(effectivePhone, name);
      return;
    }

    await _register(authUser, effectivePhone, name);
  }

  /// Sends a code to [e164]; the OTP page confirms it and [verify] then creates the profile.
  Future<void> _confirmPhone(String e164, String name) async {
    phone = PhoneHelper.parse(e164, country.value)?.pretty ?? e164;
    sending.value = true;
    String? error;
    try {
      error = await _repo.requestPhoneChange(e164);
    } on PhoneInUseException {
      phoneInUse.value = e164;
      error = 'auth.phoneInUse'.tr;
    } finally {
      sending.value = false;
    }
    if (error != null) {
      phone = '';
      Utils.getSnakBar(message: error, type: TosterTypes.failed);
      return;
    }
    _e164Phone = e164;
    _pendingName = name;
    _verifyingSocialPhone = true;
    _otpVerified = false;
    _attempts = 0;
    otpController.clear();
    _startTimer(resend: _resendAfter);
    Get.toNamed(Routes.otpRoute);
  }

  /// Creates (or links) the customer profile and signs in; [effectivePhone]
  /// may be empty for a Google/Apple account that skipped it.
  Future<void> _register(User authUser, String effectivePhone, String name) async {
    final token = _repo.currentSessionToken;
    saving.value = true;
    final CustomerModel row;
    try {
      row = await _repo.register(authUser.id, effectivePhone, name, token: token);
    } on PhoneInUseException {
      phoneInUse.value = effectivePhone;
      Utils.getSnakBar(message: 'auth.phoneInUse'.tr, type: TosterTypes.failed);
      return;
    } on ApiException catch (e) {
      Utils.getSnakBar(message: e.message, type: TosterTypes.failed);
      return;
    } catch (_) {
      Utils.getSnakBar(message: 'profile.saveFailed'.tr, type: TosterTypes.failed);
      return;
    } finally {
      saving.value = false;
    }
    _verifyingSocialPhone = false;
    _pendingName = null;
    await _session.signIn(row, token: token);
    Utils.getSnakBar(message: 'otp.success'.tr, type: TosterTypes.sucsses);
    AuthGuard.completeLogin();
  }

  @override
  void onClose() {
    _timer?.cancel();
    phoneController.dispose();
    nameController.dispose();
    otpController.dispose();
    super.onClose();
  }
}
