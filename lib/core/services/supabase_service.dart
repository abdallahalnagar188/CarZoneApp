import 'dart:developer';

import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../constance/api_paths.dart';
import '../constance/supabase_constants.dart';
import '../network/api_call.dart';
import '../network/pretty_http_logger.dart';

class SupabaseService {
  SupabaseService._();

  static SupabaseClient get client => Supabase.instance.client;

  static Future<void> init() async {
    try {
      await Supabase.initialize(
        url: SupabaseConstants.supabaseUrl,
        publishableKey: SupabaseConstants.supabasePublishableKey,
        httpClient: kDebugMode ? PrettyHttpLogger() : null,
      );
    } catch (e) {
      log('Supabase init error: $e');
    }
  }

  /// This phone moved to the backend while the app was open: nothing of Supabase may run any more.
  static Future<void> stop() async {
    try {
      await Supabase.instance.dispose();
    } catch (e) {
      log('Supabase stop error: $e');
    }
  }

  static Future<bool> healthCheck() async {
    try {
      final rows = await ApiCall.read(() => client.from(ApiEndPoints.appHealth).select().limit(1), retries: 0);
      return rows.isNotEmpty;
    } catch (e) {
      log('Supabase health error: $e');
      return false;
    }
  }
}
