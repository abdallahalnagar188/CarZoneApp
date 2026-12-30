import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show SharedPreferencesLocalStorage;

import '../constance/supabase_constants.dart';
import '../local/cache_helper.dart';

/// What the phone remembers for the backend.
abstract interface class BackendStorage {
  Future<bool> isSwitched();
  Future<void> setSwitched();
  Future<String?> readSession();
  Future<void> writeSession(String? value);
}

/// Tokens in the keychain / keystore, like the token the app already keeps there.
class PhoneStorage implements BackendStorage {
  const PhoneStorage();

  static const _switched = 'backendSwitched';
  static const _session = 'backendSession';

  @override
  Future<bool> isSwitched() async => (await SharedPreferences.getInstance()).getBool(_switched) ?? false;

  @override
  Future<void> setSwitched() async => (await SharedPreferences.getInstance()).setBool(_switched, true);

  @override
  Future<String?> readSession() => CacheHelper.safeRead(key: _session);

  @override
  Future<void> writeSession(String? value) =>
      value == null ? CacheHelper.clearCache(key: _session) : CacheHelper.assignSecureData(key: _session, value: value);
}

/// The sign-in made before this phone moved to the backend.
class PreviousLogin {
  final String refreshToken;
  final String? phone;
  final String? provider;

  const PreviousLogin({required this.refreshToken, this.phone, this.provider});
}

abstract interface class PreviousSession {
  Future<PreviousLogin?> read();
  Future<void> forget();
}

/// Reads the session supabase_flutter saved, without starting Supabase: starting it would use the token up.
class SupabasePreviousSession implements PreviousSession {
  const SupabasePreviousSession();

  Future<SharedPreferencesLocalStorage> _open() async {
    // The key Supabase.initialize uses for this project.
    final project = Uri.parse(SupabaseConstants.supabaseUrl).host.split('.').first;
    final storage = SharedPreferencesLocalStorage(persistSessionKey: 'sb-$project-auth-token');
    await storage.initialize();
    return storage;
  }

  @override
  Future<PreviousLogin?> read() async {
    try {
      final saved = await (await _open()).accessToken();
      if (saved == null) return null;
      final json = jsonDecode(saved) as Map<String, dynamic>;
      final token = json['refresh_token'];
      if (token is! String || token.isEmpty) return null;
      final user = json['user'];
      final confirmed = user is Map && user['phone_confirmed_at'] != null;
      final phone = confirmed ? user['phone']?.toString() ?? '' : '';
      final meta = user is Map ? user['app_metadata'] : null;
      return PreviousLogin(
        refreshToken: token,
        phone: phone.isEmpty ? null : '+${phone.replaceFirst('+', '')}',
        provider: meta is Map ? meta['provider']?.toString() : null,
      );
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> forget() async => (await _open()).removePersistedSession();
}
