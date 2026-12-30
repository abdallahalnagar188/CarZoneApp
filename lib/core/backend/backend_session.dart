import 'dart:async';
import 'dart:convert';
import 'dart:developer' as dev;

import 'package:supabase_flutter/supabase_flutter.dart' show AuthChangeEvent, AuthState, Session, User;

import 'backend_storage.dart';

/// The tokens of the signed-in person and what the sign-in told us about them.
class BackendLogin {
  final String accessToken;
  final String refreshToken;
  final DateTime expiresAt;
  final String accountId;

  /// A number this account confirmed with a code.
  final String? phone;

  /// google, apple or phone.
  final String provider;
  final String? name;

  const BackendLogin({
    required this.accessToken,
    required this.refreshToken,
    required this.expiresAt,
    required this.accountId,
    this.phone,
    this.provider = 'phone',
    this.name,
  });

  BackendLogin copy({String? accessToken, String? refreshToken, DateTime? expiresAt, String? phone}) => BackendLogin(
        accessToken: accessToken ?? this.accessToken,
        refreshToken: refreshToken ?? this.refreshToken,
        expiresAt: expiresAt ?? this.expiresAt,
        accountId: accountId,
        phone: phone ?? this.phone,
        provider: provider,
        name: name,
      );

  Map<String, dynamic> toJson() => {
        'access': accessToken,
        'refresh': refreshToken,
        'expires': expiresAt.toIso8601String(),
        'account': accountId,
        'phone': phone,
        'provider': provider,
        'name': name,
      };

  factory BackendLogin.fromJson(Map<String, dynamic> json) => BackendLogin(
        accessToken: json['access'] as String,
        refreshToken: json['refresh'] as String,
        expiresAt: DateTime.parse(json['expires'] as String),
        accountId: json['account'] as String,
        phone: json['phone'] as String?,
        provider: json['provider'] as String? ?? 'phone',
        name: json['name'] as String?,
      );

  /// The same person as the type the screens already read.
  User get user => User(
        id: accountId,
        appMetadata: {'provider': provider},
        userMetadata: {if (name != null) 'full_name': name},
        aud: 'authenticated',
        phone: phone,
        phoneConfirmedAt: phone == null ? null : '1970-01-01T00:00:00Z',
        createdAt: '1970-01-01T00:00:00Z',
      );

  Session get session => Session(accessToken: accessToken, refreshToken: refreshToken, tokenType: 'bearer', user: user);
}

/// Who is signed in. Sends the same events Supabase did, so the app reacts as before.
class BackendSession {
  BackendSession(this._storage);

  final BackendStorage _storage;
  final _changes = StreamController<AuthState>.broadcast();
  BackendLogin? _login;

  BackendLogin? get login => _login;
  bool get signedIn => _login != null;
  User? get user => _login?.user;
  Stream<AuthState> get changes => _changes.stream;

  Future<void> restore() async {
    try {
      final saved = await _storage.readSession();
      if (saved != null) _login = BackendLogin.fromJson(jsonDecode(saved) as Map<String, dynamic>);
    } catch (e) {
      dev.log('[BackendSession] saved session not readable: $e');
    }
  }

  Future<void> save(BackendLogin login, AuthChangeEvent event) async {
    _login = login;
    await _write(jsonEncode(login.toJson()));
    _changes.add(AuthState(event, login.session));
  }

  /// Without an event: nobody was signed in through this session yet.
  Future<void> forget() async {
    _login = null;
    await _write(null);
  }

  Future<void> end() async {
    if (_login == null) return;
    await forget();
    _changes.add(const AuthState(AuthChangeEvent.signedOut, null));
  }

  /// Tells the listeners where they stand after the phone moved while the app was open.
  void announce() => _changes.add(AuthState(signedIn ? AuthChangeEvent.signedIn : AuthChangeEvent.signedOut, _login?.session));

  /// A phone that cannot write its keychain keeps the session until it closes.
  Future<void> _write(String? value) async {
    try {
      await _storage.writeSession(value);
    } catch (e) {
      dev.log('[BackendSession] session not saved: $e');
    }
  }
}
