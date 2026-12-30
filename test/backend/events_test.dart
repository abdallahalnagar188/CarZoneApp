import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:washup/core/backend/backend_client.dart';
import 'package:washup/core/backend/backend_events.dart';
import 'package:washup/core/backend/backend_session.dart';
import 'package:washup/core/backend/release_gate.dart';

import 'support.dart';

void main() {
  late List<StreamController<List<int>>> connections;
  late BackendEvents events;
  late List<String> changes;
  late int reconnected;
  late int status;

  setUp(() async {
    connections = [];
    changes = [];
    reconnected = 0;
    status = 200;
    final session = BackendSession(MemoryStorage(session: saved('old')));
    await session.restore();
    events = BackendEvents(
      BackendClient(
        address: address,
        session: session,
        gate: ReleaseGate(version: '')..load = () async => config(),
        version: '',
        platform: 'ios',
        httpClient: MockClient.streaming((request, _) async {
          if (request.url.path.endsWith('/auth/refresh')) return _whole(refused(401, 'UNAUTHENTICATED'));
          expect(request.headers['Accept'], 'text/event-stream');
          if (status != 200) return _whole(refused(status, 'UNAUTHENTICATED'));
          final body = StreamController<List<int>>();
          connections.add(body);
          return http.StreamedResponse(body.stream, 200);
        }),
      ),
      delays: const [0],
    );
    events.start(onChange: (kind, id) => changes.add('$kind $id'), onReconnected: () => reconnected++);
    await pumpEventQueue();
  });
  tearDown(() => events.stop());

  void send(String text) => connections.last.add(utf8.encode(text));
  Future<void> connected(int n) async {
    for (var i = 0; i < 40 && connections.length < n; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(connections, hasLength(n));
  }

  test('says what changed, also when a message arrives in pieces', () async {
    send('retry: 3000\nevent: ready\ndata: {}\n\n');
    send(': still here\n\nevent: change\ndata: {"kind":"ord');
    await pumpEventQueue();
    expect(events.connected, isTrue);
    expect(changes, isEmpty);
    send('er","id":"or_1"}\n\nevent: change\ndata: {"kind":"notification","id":"cn_1"}\n\n');
    await pumpEventQueue();
    expect(changes, ['order or_1', 'notification cn_1']);
    expect(reconnected, 0);
  });

  test('connects again when the server ends the stream, and says there was a gap', () async {
    send('event: ready\ndata: {}\n\n');
    await pumpEventQueue();
    await connections.last.close();
    await connected(2);
    send('event: ready\ndata: {}\n\n');
    await pumpEventQueue();
    expect(reconnected, 1);
  });

  test('does not connect again after it was stopped or the session ended', () async {
    send('event: ready\ndata: {}\n\n');
    await pumpEventQueue();
    events.stop();
    await Future<void>.delayed(const Duration(milliseconds: 700));
    expect(connections, hasLength(1));

    status = 401;
    events.start(onChange: (_, __) {}, onReconnected: () {});
    await Future<void>.delayed(const Duration(milliseconds: 700));
    status = 200;
    await Future<void>.delayed(const Duration(milliseconds: 700));
    expect(connections, hasLength(1));
  });
}

http.StreamedResponse _whole(http.Response r) => http.StreamedResponse(Stream.value(r.bodyBytes), r.statusCode, headers: r.headers);
