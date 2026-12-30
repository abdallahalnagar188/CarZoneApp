import 'dart:async';
import 'dart:convert';
import 'dart:developer' as dev;
import 'dart:math';

import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart' show AuthChangeEvent, PostgrestException;

import '../network/api_call.dart';
import 'backend_session.dart';
import 'backend_storage.dart';
import 'release_gate.dart';

/// The backend refused a request on purpose. [message] is its code in small letters (`slot_unavailable`, `phone_in_use`):
/// the same place and names the booking functions of Supabase used, so the screens read both the same way.
class BackendRefusal extends PostgrestException {
  final int status;

  /// What the server says to the person, in Arabic.
  final String text;

  BackendRefusal({required String code, required this.status, required this.text}) : super(message: code.toLowerCase(), code: '$status', details: text);
}

/// A random (version 4) UUID.
String newKey() {
  final random = Random.secure();
  final bytes = List<int>.generate(16, (_) => random.nextInt(256));
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  final hex = [for (final b in bytes) b.toRadixString(16).padLeft(2, '0')].join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
}

/// One way to call the backend. A request returns the `data` of the reply, or throws [BackendRefusal] when the server said
/// no and an [ApiException] when it could not answer. Wrap it in ApiCall.read / ApiCall.write like every other request.
class BackendClient {
  BackendClient({
    required this.address,
    required this.session,
    required this.gate,
    required this.version,
    required this.platform,
    http.Client? httpClient,
  }) : _http = httpClient ?? http.Client();

  final String address;
  final BackendSession session;
  final ReleaseGate gate;
  final String version;
  final String platform;
  final http.Client _http;

  static const _timeout = Duration(seconds: 15);

  /// Renewed this long before it ends, so a request does not start with a token about to expire.
  static const _early = Duration(seconds: 60);

  Future<BackendLogin?>? _refreshing;

  Uri _uri(String path, [Map<String, Object?>? query]) {
    final values = {for (final e in (query ?? const {}).entries) if (e.value != null) e.key: '${e.value}'};
    return Uri.parse('$address/api/v1$path').replace(queryParameters: values.isEmpty ? null : values);
  }

  Map<String, String> _headers({String? token, bool json = false, String? key}) => {
        'Accept': 'application/json',
        if (json) 'Content-Type': 'application/json',
        if (version.isNotEmpty) 'X-App-Version': version,
        'X-App-Platform': platform,
        if (token != null) 'Authorization': 'Bearer $token',
        if (key != null) 'Idempotency-Key': key,
      };

  /// What everybody may read.
  Future<dynamic> open(String path, [Map<String, Object?>? query]) => _send('GET', path, query: query, signedIn: false);

  Future<dynamic> get(String path, [Map<String, Object?>? query]) => _send('GET', path, query: query);

  Future<dynamic> post(String path, {Object? body, bool signedIn = true, String? key}) =>
      _send('POST', path, body: body ?? const {}, signedIn: signedIn, key: key);

  Future<dynamic> put(String path, {Object? body}) => _send('PUT', path, body: body ?? const {});

  Future<dynamic> patch(String path, Object body) => _send('PATCH', path, body: body);

  Future<dynamic> delete(String path, {Object? body}) => _send('DELETE', path, body: body);

  Future<dynamic> _send(String method, String path, {Map<String, Object?>? query, Object? body, bool signedIn = true, String? key}) async {
    Future<http.Response> attempt(String? token) async {
      final request = http.Request(method, _uri(path, query))..headers.addAll(_headers(token: token, json: body != null, key: key));
      if (body != null) request.body = jsonEncode(body);
      return http.Response.fromStream(await _http.send(request));
    }

    if (!signedIn) return _read(await attempt(null));
    final token = await _token();
    var reply = await attempt(token);
    if (reply.statusCode == 401) {
      // Ended on the server before its time, or renewed meanwhile by another request.
      final renewed = await refresh(used: token);
      if (renewed == null) throw const ApiException(ApiErrorType.unauthorized);
      reply = await attempt(renewed.accessToken);
      if (reply.statusCode == 401) throw const ApiException(ApiErrorType.unauthorized);
    }
    return _read(reply);
  }

  /// A connection that stays open (server-sent events).
  Future<http.StreamedResponse> stream(String path) async {
    Future<http.StreamedResponse> attempt(String token) => _http.send(http.Request('GET', _uri(path))
      ..headers.addAll(_headers(token: token))
      ..headers['Accept'] = 'text/event-stream');
    final token = await _token();
    var reply = await attempt(token).timeout(_timeout);
    if (reply.statusCode == 401) {
      await reply.stream.drain<void>();
      final renewed = await refresh(used: token);
      if (renewed == null) throw const ApiException(ApiErrorType.unauthorized);
      reply = await attempt(renewed.accessToken).timeout(_timeout);
    }
    if (reply.statusCode != 200) _read(await http.Response.fromStream(reply));
    return reply;
  }

  Future<String> _token() async {
    final login = session.login;
    if (login == null) throw const ApiException(ApiErrorType.unauthorized);
    if (DateTime.now().isBefore(login.expiresAt.subtract(_early))) return login.accessToken;
    try {
      final renewed = await refresh(used: login.accessToken);
      if (renewed == null) throw const ApiException(ApiErrorType.unauthorized);
      return renewed.accessToken;
    } on ApiException catch (e) {
      // Not renewed in time, but still good for a moment.
      if (e.type != ApiErrorType.unauthorized && DateTime.now().isBefore(login.expiresAt)) return login.accessToken;
      rethrow;
    }
  }

  /// One renewal at a time: the requests that need it wait for the same answer. Null when the server ended the session;
  /// only that signs the person out. A connection problem throws and changes nothing.
  Future<BackendLogin?> refresh({required String used}) {
    final login = session.login;
    if (login == null) return Future.value(null);
    if (login.accessToken != used) return Future.value(login);
    return _refreshing ??= _refresh(login).whenComplete(() => _refreshing = null);
  }

  Future<BackendLogin?> _refresh(BackendLogin login) async {
    final http.Response reply;
    try {
      reply = await _http
          .post(_uri('/customer/auth/refresh'), headers: _headers(json: true), body: jsonEncode({'refresh_token': login.refreshToken}))
          .timeout(_timeout);
    } catch (e) {
      throw ApiException.from(e) ?? ApiException(ApiErrorType.offline, e);
    }
    // Signed out, or in as someone else, while waiting: that answer is nobody's now.
    if (!identical(session.login, login)) return session.login;
    if (reply.statusCode == 401) {
      dev.log('[BackendClient] the session has ended');
      await session.end();
      return null;
    }
    final Map<String, dynamic> data;
    try {
      data = Map<String, dynamic>.from(_read(reply) as Map);
    } on BackendRefusal catch (e) {
      // Too many requests, for example: the session itself was not refused.
      throw ApiException(ApiErrorType.server, e);
    }
    final next = login.copy(
      accessToken: data['access_token'] as String,
      refreshToken: data['refresh_token'] as String,
      expiresAt: _expiry(data),
    );
    await session.save(next, AuthChangeEvent.tokenRefreshed);
    return next;
  }

  static DateTime _expiry(Map<String, dynamic> data) => DateTime.now().add(Duration(seconds: (data['expires_in'] as num).toInt()));

  dynamic _read(http.Response reply) {
    Map<String, dynamic> json;
    try {
      json = Map<String, dynamic>.from(jsonDecode(utf8.decode(reply.bodyBytes)) as Map);
    } catch (_) {
      json = const {};
    }
    final status = reply.statusCode;
    if (status >= 200 && status < 300 && json['status'] == true) return json['data'];
    final code = json['code']?.toString() ?? '';
    if (status == 426 || code == 'MAINTENANCE') unawaited(gate.refused(update: status == 426));
    // A reply that is not ours comes from something in between (a proxy, the sign-in page of a Wi-Fi).
    if (status >= 500 || status == 426 || code.isEmpty) throw ApiException(ApiErrorType.server, 'HTTP $status $code');
    throw BackendRefusal(code: code, status: status, text: json['message']?.toString() ?? '');
  }

  // ---- Configuration and signing in

  Future<Map<String, dynamic>> release() async {
    final reply = await _http.get(_uri('/app/config', {'app': 'customer', 'platform': platform}), headers: _headers()).timeout(_timeout);
    return Map<String, dynamic>.from(_read(reply) as Map);
  }

  Future<void> sendCode(String phone) => post('/customer/auth/otp', body: {'phone': phone}, signedIn: false);

  Future<BackendLogin> verifyCode(String phone, String code) =>
      _signIn('/customer/auth/otp/verify', {'phone': phone, 'code': code}, phone: phone, provider: 'phone');

  Future<BackendLogin> signInWithGoogle(String idToken) => _signIn('/customer/auth/google', {'id_token': idToken}, provider: 'google');

  Future<BackendLogin> signInWithApple({required String idToken, required String nonce, String? authorizationCode, String? name}) => _signIn(
        '/customer/auth/apple',
        {'id_token': idToken, 'nonce': nonce, if (authorizationCode != null) 'authorization_code': authorizationCode},
        provider: 'apple',
        name: name,
      );

  Future<BackendLogin> exchange(PreviousLogin before) => _signIn(
        '/customer/auth/exchange',
        {'refresh_token': before.refreshToken},
        phone: before.phone,
        provider: before.provider ?? 'phone',
      );

  Future<BackendLogin> _signIn(String path, Map<String, Object?> body, {required String provider, String? phone, String? name}) async {
    final data = Map<String, dynamic>.from(await post(path, body: body, signedIn: false) as Map);
    final customer = data['customer'];
    final known = customer is Map ? customer['phone']?.toString() : null;
    final login = BackendLogin(
      accessToken: data['access_token'] as String,
      refreshToken: data['refresh_token'] as String,
      expiresAt: _expiry(data),
      accountId: data['account_id'] as String,
      phone: phone ?? (known?.isEmpty ?? true ? null : known),
      provider: provider,
      name: name ?? data['suggested_name']?.toString(),
    );
    await session.save(login, AuthChangeEvent.signedIn);
    return login;
  }

  Future<void> confirmPhone(String phone, String code) async {
    await post('/customer/me/phone/verify', body: {'phone': phone, 'code': code});
    final login = session.login;
    if (login != null) await session.save(login.copy(phone: phone), AuthChangeEvent.userUpdated);
  }

  /// Ends the session on the server too when it can be reached; on this phone always.
  Future<void> signOut() async {
    if (!session.signedIn) return;
    try {
      await post('/customer/auth/logout').timeout(const Duration(seconds: 5));
    } catch (e) {
      dev.log('[BackendClient] sign-out not confirmed by the server: $e');
    }
    await session.end();
  }
}
