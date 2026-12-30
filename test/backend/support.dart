import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:washup/core/backend/backend.dart';
import 'package:washup/core/backend/backend_client.dart';
import 'package:washup/core/backend/backend_session.dart';
import 'package:washup/core/backend/backend_storage.dart';
import 'package:washup/core/backend/release_gate.dart';

const address = 'https://api.washup.test';

class MemoryStorage implements BackendStorage {
  bool switched;
  String? session;

  MemoryStorage({this.switched = false, this.session});

  @override
  Future<bool> isSwitched() async => switched;
  @override
  Future<void> setSwitched() async => switched = true;
  @override
  Future<String?> readSession() async => session;
  @override
  Future<void> writeSession(String? value) async => session = value;
}

class MemoryPrevious implements PreviousSession {
  PreviousLogin? login;

  MemoryPrevious([this.login]);

  @override
  Future<PreviousLogin?> read() async => login;
  @override
  Future<void> forget() async => login = null;
}

/// Answers by "METHOD /path" and remembers every request.
class FakeServer {
  final requests = <http.Request>[];
  final Map<String, FutureOr<http.Response> Function(http.Request)> routes;

  FakeServer(this.routes);

  late final client = MockClient((request) async {
    requests.add(request);
    final name = '${request.method} ${request.url.path.replaceFirst('/api/v1', '')}';
    final answer = routes[name];
    if (answer == null) throw http.ClientException('no answer for $name', request.url);
    return answer(request);
  });

  Iterable<http.Request> to(String path) => requests.where((r) => r.url.path == '/api/v1$path');
}

const _json = {'content-type': 'application/json; charset=utf-8'};

http.Response ok(Object? data) => http.Response(jsonEncode({'status': true, 'message': '', 'data': data}), 200, headers: _json);

http.Response refused(int status, String code) =>
    http.Response(jsonEncode({'status': false, 'code': code, 'message': 'نص', 'data': null}), status, headers: _json);

Map<String, dynamic> tokens(String name) =>
    {'access_token': 'access-$name', 'token_type': 'Bearer', 'refresh_token': 'refresh-$name', 'expires_in': 1800};

Map<String, dynamic> signedIn(String name, {Map<String, dynamic>? customer}) =>
    {...tokens(name), 'account_id': 'account-1', 'customer': customer, 'suggested_name': null};

Map<String, dynamic> config({bool open = false, String minimum = '1.0.0', Object? maintenance}) => {
      'app': 'customer',
      'platform': 'android',
      'minimum_version': minimum,
      'latest_version': '9.0.0',
      'store_url': 'https://store.example/washup',
      'maintenance': maintenance,
      'open': open,
    };

BackendLogin login(String name, {Duration left = const Duration(minutes: 30)}) => BackendLogin(
      accessToken: 'access-$name',
      refreshToken: 'refresh-$name',
      expiresAt: DateTime.now().add(left),
      accountId: 'account-1',
      phone: '+201001234567',
    );

String saved(String name, {Duration left = const Duration(minutes: 30)}) => jsonEncode(login(name, left: left).toJson());

/// A client on its own, signed in as "old".
Future<(BackendClient, MemoryStorage)> clientOn(FakeServer server, {Duration left = const Duration(minutes: 30)}) async {
  final storage = MemoryStorage(switched: true, session: saved('old', left: left));
  final session = BackendSession(storage);
  await session.restore();
  final gate = ReleaseGate(version: '1.1.6');
  final client = BackendClient(
    address: address, session: session, gate: gate, version: '1.1.6', platform: 'android', httpClient: server.client,
  );
  gate.load = client.release;
  return (client, storage);
}

Future<void> startBackend(FakeServer server, {MemoryStorage? storage, MemoryPrevious? previous, String to = address, String version = '1.1.6'}) =>
    Backend.start(
      address: to,
      platform: 'android',
      version: () async => version,
      storage: storage ?? MemoryStorage(),
      previous: previous ?? MemoryPrevious(),
      httpClient: server.client,
    );
