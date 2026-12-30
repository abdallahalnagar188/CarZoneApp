import 'dart:async';
import 'dart:developer' as dev;

import 'package:app_links/app_links.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';

import '../backend/backend.dart';
import '../constance/supabase_constants.dart';
import '../routing/app_routes.dart';
import 'app_ready_gate.dart';
import 'washup_db_service.dart';

class DeepLinkService extends GetxService {
  final _appLinks = AppLinks();
  StreamSubscription<Uri>? _linkSub;
  String? _lastHandledBranchId;
  DateTime? _lastHandledTime;

  // A link that arrives before the splash/onboarding has opened the main
  // screen waits here; otherwise Get.offAllNamed(main) would wipe the wash page.
  bool _appReady = false;
  String? _pendingBranchId;

  String? get pendingBranchId => _pendingBranchId;

  /// `share-wash` of the environment this build talks to (`SHARE_BASE_URL`,
  /// stage by default — see `env/README.md`).
  static const String supabaseShareBaseUrl = SupabaseConstants.shareBaseUrl;

  static String buildShareUrl(String branchId) =>
      Backend.on ? '${Backend.maybe!.address}/s/$branchId' : '$supabaseShareBaseUrl?id=$branchId';

  static String buildAppSchemeUrl(String branchId) => 'washup://wash?id=$branchId';

  Future<DeepLinkService> init() async {
    _initColdStart();
    _initWarmStream();
    return this;
  }

  Future<void> _initColdStart() async {
    try {
      final initialUri = await _appLinks.getInitialLink();
      if (initialUri != null) {
        dev.log('[DeepLinkService] Cold start link detected: $initialUri');
        handleUri(initialUri);
      }
    } catch (e) {
      dev.log('[DeepLinkService] Error getting initial deep link: $e');
    }
  }

  void _initWarmStream() {
    _linkSub = _appLinks.uriLinkStream.listen(
      (uri) {
        dev.log('[DeepLinkService] Warm link stream detected: $uri');
        handleUri(uri);
      },
      onError: (err) {
        dev.log('[DeepLinkService] Link stream error: $err');
      },
    );
  }

  /// Parses and navigates if the URI is a valid Wash Up content deep link.
  bool handleUri(Uri uri) {
    // Ignore Supabase Auth links (login-callback, OAuth tokens, password reset)
    if (uri.host == 'login-callback' ||
        uri.fragment.contains('access_token') ||
        uri.queryParameters.containsKey('code') ||
        uri.queryParameters.containsKey('token_hash')) {
      dev.log('[DeepLinkService] Supabase auth link passed to Supabase client.');
      return false;
    }

    // washup://booking?id=<order id>
    if (uri.scheme == 'washup' && uri.host == 'booking') {
      final orderId = uri.queryParameters['id'];
      if (orderId == null || orderId.isEmpty) return false;
      AppReadyGate.run(() {
        if (Get.currentRoute == Routes.bookingDetailsRoute && Get.arguments == orderId) return;
        // Another booking page may be open: open this one on top (GAP-032).
        Get.toNamed(Routes.bookingDetailsRoute, arguments: orderId, preventDuplicates: false);
      });
      return true;
    }

    final branchId = extractBranchId(uri);
    if (branchId != null && branchId.isNotEmpty) {
      // Prevent duplicate double-firings within 1.5 seconds
      final now = DateTime.now();
      if (_lastHandledBranchId == branchId &&
          _lastHandledTime != null &&
          now.difference(_lastHandledTime!).inMilliseconds < 1500) {
        return true;
      }
      _lastHandledBranchId = branchId;
      _lastHandledTime = now;

      _navigateToWash(branchId);
      return true;
    }

    return false;
  }

  /// Extracts the target branchId from various supported URI formats:
  /// - washup://wash?id=br_oasis_nasr
  /// - washup://wash/br_oasis_nasr
  /// - washup://branch/br_oasis_nasr
  /// - https://.../share-wash?id=br_oasis_nasr
  /// - https://.../wash/br_oasis_nasr
  /// - https://.../s/br_oasis_nasr
  String? extractBranchId(Uri uri) {
    // 1. Check query parameter `id`
    final queryId = uri.queryParameters['id'];
    if (queryId != null && queryId.isNotEmpty) {
      return queryId;
    }

    // 2. Check path segments
    final host = uri.host.toLowerCase();
    final path = uri.path.toLowerCase();

    if (host == 'wash' || host == 'branch') {
      final segments = uri.pathSegments;
      if (segments.isNotEmpty && segments.first.isNotEmpty) {
        return segments.first;
      }
    }

    if (path.contains('/wash/') || path.contains('/branch/') || path.startsWith('/s/')) {
      final segments = uri.pathSegments;
      if (segments.isNotEmpty) {
        return segments.last;
      }
    }

    return null;
  }

  /// Called once the main screen is on top (after splash or onboarding).
  /// Opens a wash page that was requested by a link while the app was starting.
  void markAppReady() {
    if (_appReady) return;
    _appReady = true;
    // Notification taps that launched the app wait on the same moment.
    AppReadyGate.markReady();
    final pending = _pendingBranchId;
    if (pending == null) return;
    _pendingBranchId = null;
    // Let the main route finish pushing before stacking the wash page on it.
    WidgetsBinding.instance.addPostFrameCallback((_) => _navigateToWash(pending));
  }

  Future<void> _navigateToWash(String branchId) async {
    if (!_appReady) {
      dev.log('[DeepLinkService] App not ready yet, holding link for $branchId');
      _pendingBranchId = branchId;
      return;
    }
    try {
      // Ensure DB master data is synced from Supabase before opening details
      if (Get.isRegistered<WashUpDbService>()) {
        final db = Get.find<WashUpDbService>();
        if (!db.isSynced.value) {
          await db.fetchFromSupabase();
        }
      }

      // Check if current route is already washDetails with the same branchId
      if (Get.currentRoute == Routes.washDetailsRoute && Get.arguments == branchId) {
        return;
      }

      // Another wash page may be open: open this one on top (GAP-032).
      Get.toNamed(Routes.washDetailsRoute, arguments: branchId, preventDuplicates: false);
    } catch (e) {
      dev.log('[DeepLinkService] Navigation to wash failed: $e');
    }
  }

  @override
  void onClose() {
    _linkSub?.cancel();
    super.onClose();
  }
}
