import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart' show AuthChangeEvent;
import 'package:washup/core/backend/backend_client.dart';
import 'package:washup/core/network/api_call.dart';

import 'support.dart';

void main() {
  http.Response mine(http.Request r) =>
      r.headers['Authorization'] == 'Bearer access-new' ? ok({'id': 'cu_1'}) : refused(401, 'UNAUTHENTICATED');

  test('requests that find the session expired together renew it once', () async {
    final server = FakeServer({
      'GET /customer/me': mine,
      'POST /customer/auth/refresh': (_) async {
        await Future<void>.delayed(const Duration(milliseconds: 30));
        return ok(tokens('new'));
      },
    });
    final (client, storage) = await clientOn(server);
    final answers = await Future.wait(List.generate(5, (_) => client.get('/customer/me')));
    expect(answers, everyElement({'id': 'cu_1'}));
    expect(server.to('/customer/auth/refresh'), hasLength(1));
    expect(jsonDecode(server.to('/customer/auth/refresh').single.body), {'refresh_token': 'refresh-old'});
    expect(storage.session, contains('refresh-new'));
    expect(client.session.login!.phone, '+201001234567', reason: 'only the tokens change');
  });

  test('a token about to end is renewed before the request', () async {
    final server = FakeServer({'GET /customer/me': mine, 'POST /customer/auth/refresh': (_) => ok(tokens('new'))});
    final (client, _) = await clientOn(server, left: const Duration(seconds: 20));
    await client.get('/customer/me');
    expect(server.requests.map((r) => r.url.path), ['/api/v1/customer/auth/refresh', '/api/v1/customer/me']);
  });

  test('only a refused renewal signs the person out', () async {
    final server = FakeServer({'GET /customer/me': mine, 'POST /customer/auth/refresh': (_) => refused(401, 'UNAUTHENTICATED')});
    final (client, storage) = await clientOn(server);
    final events = <AuthChangeEvent>[];
    client.session.changes.listen((c) => events.add(c.event));
    await expectLater(client.get('/customer/me'), throwsA(isA<ApiException>().having((e) => e.type, 'type', ApiErrorType.unauthorized)));
    await pumpEventQueue();
    expect(client.session.signedIn, isFalse);
    expect(storage.session, isNull);
    expect(events, [AuthChangeEvent.signedOut]);
  });

  for (final (name, answer) in <(String, FutureOr<http.Response> Function(http.Request))>[
    ('no connection', (r) => throw http.ClientException('offline', r.url)),
    ('a broken server', (_) => http.Response('<html>bad gateway</html>', 502)),
    ('too many requests', (_) => refused(429, 'TOO_MANY_REQUESTS')),
    ('the page of a hotel Wi-Fi', (_) => http.Response('<html>sign in</html>', 200)),
  ]) {
    test('$name during the renewal keeps the session', () async {
      final server = FakeServer({'GET /customer/me': mine, 'POST /customer/auth/refresh': answer});
      final (client, storage) = await clientOn(server);
      await expectLater(client.get('/customer/me'), throwsA(isA<ApiException>().having((e) => e.isTransient, 'transient', isTrue)));
      expect(client.session.signedIn, isTrue);
      expect(storage.session, contains('refresh-old'));
    });
  }

  test('a renewal that answers after signing out does not sign in again', () async {
    final late = Completer<http.Response>();
    final server = FakeServer({'GET /customer/me': mine, 'POST /customer/auth/refresh': (_) => late.future});
    final (client, storage) = await clientOn(server);
    final request = expectLater(client.get('/customer/me'), throwsA(isA<ApiException>()));
    await pumpEventQueue();
    await client.session.end();
    late.complete(ok(tokens('new')));
    await request;
    expect(client.session.signedIn, isFalse);
    expect(storage.session, isNull);
  });

  test('a refusal carries the small-letter code the screens know, and is not an outage', () async {
    final server = FakeServer({'POST /customer/orders': (_) => refused(409, 'slot_unavailable'), 'POST /customer/me/phone': (_) => refused(409, 'PHONE_IN_USE')});
    final (client, _) = await clientOn(server);
    for (final (path, code) in [('/customer/orders', 'slot_unavailable'), ('/customer/me/phone', 'phone_in_use')]) {
      await expectLater(
        client.post(path),
        throwsA(isA<BackendRefusal>().having((e) => e.message, 'code', code).having(ApiException.from, 'outage', isNull)),
      );
    }
  });

  test('every request names the version and the platform; what everybody may read names nobody', () async {
    final server = FakeServer({'GET /customer/home': (_) => ok({}), 'GET /customer/me': (_) => ok(null)});
    final (client, _) = await clientOn(server);
    await client.open('/customer/home');
    await client.get('/customer/me');
    for (final r in server.requests) {
      expect(r.headers['X-App-Version'], '1.1.6');
      expect(r.headers['X-App-Platform'], 'android');
    }
    expect(server.requests.first.headers.containsKey('Authorization'), isFalse);
    expect(server.requests.last.headers['Authorization'], 'Bearer access-old');
  });

  test('signing out ends the session here even when the server cannot be reached', () async {
    final (client, storage) = await clientOn(FakeServer({}));
    await client.signOut();
    expect(client.session.signedIn, isFalse);
    expect(storage.session, isNull);
  });

  test('keys are random version 4 UUIDs', () {
    final keys = List.generate(50, (_) => newKey());
    expect(keys.toSet(), hasLength(50));
    expect(keys, everyElement(matches(RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'))));
  });
}
