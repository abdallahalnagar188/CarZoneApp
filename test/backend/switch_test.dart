import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:washup/core/backend/backend.dart';
import 'package:washup/core/backend/backend_storage.dart';
import 'package:washup/core/backend/release_gate.dart';
import 'package:washup/core/constance/supabase_constants.dart';
import 'package:washup/core/services/deep_link_service.dart';

import 'support.dart';

void main() {
  tearDown(Backend.reset);

  const before = PreviousLogin(refreshToken: 'supabase-token', phone: '+201001234567');

  group('the switch', () {
    test('is off without an address: no request, nothing stored', () async {
      final server = FakeServer({});
      final storage = MemoryStorage(switched: true);
      await startBackend(server, to: '', storage: storage);
      expect(Backend.on, isFalse);
      expect(Backend.maybe, isNull);
      expect(server.requests, isEmpty);
      expect(Backend.buildAddress, isEmpty, reason: 'a build without the define must stay on Supabase');
    });

    test('stays off while the backend is closed or cannot be reached', () async {
      for (final server in [
        FakeServer({'GET /app/config': (_) => ok(config())}),
        FakeServer({}),
        FakeServer({'GET /app/config': (_) => http.Response('oops', 500)}),
      ]) {
        final storage = MemoryStorage();
        final previous = MemoryPrevious(before);
        await startBackend(server, storage: storage, previous: previous);
        expect(Backend.on, isFalse);
        expect(storage.switched, isFalse);
        expect(previous.login, isNotNull, reason: 'Supabase still needs its session');
      }
    });

    test('does not hold the start of the app for a slow answer', () async {
      final server = FakeServer({'GET /app/config': (_) => Future.delayed(const Duration(seconds: 8), () => ok(config(open: true)))});
      final watch = Stopwatch()..start();
      await startBackend(server);
      expect(watch.elapsed, lessThan(const Duration(seconds: 4)));
      expect(Backend.on, isFalse);
    });

    test('goes on for good, and the customer stays signed in', () async {
      final server = FakeServer({
        'GET /app/config': (_) => ok(config(open: true)),
        'POST /customer/auth/exchange': (_) => ok(signedIn('new', customer: {'id': 'cu_1', 'phone': '+201001234567'})),
      });
      final storage = MemoryStorage();
      final previous = MemoryPrevious(before);
      await startBackend(server, storage: storage, previous: previous);
      expect(Backend.on, isTrue);
      expect(jsonDecode(server.to('/customer/auth/exchange').single.body), {'refresh_token': 'supabase-token'});
      expect(Backend.session.user!.id, 'account-1');
      expect(Backend.session.user!.phoneConfirmedAt, isNotNull);
      expect(previous.login, isNull);

      // The next start asks nobody whether to switch.
      final offline = FakeServer({});
      await startBackend(offline, storage: storage, previous: previous);
      expect(Backend.on, isTrue);
      expect(Backend.session.signedIn, isTrue);
      expect(offline.to('/customer/auth/exchange'), isEmpty);
    });

    test('a refused exchange means signing in again, and is not repeated', () async {
      final server = FakeServer({
        'GET /app/config': (_) => ok(config(open: true)),
        'POST /customer/auth/exchange': (_) => refused(401, 'UNAUTHENTICATED'),
      });
      final previous = MemoryPrevious(before);
      await startBackend(server, previous: previous);
      expect(Backend.on, isTrue);
      expect(Backend.session.signedIn, isFalse);
      expect(previous.login, isNull);
    });

    test('an exchange that got no answer is tried at the next start', () async {
      final storage = MemoryStorage();
      final previous = MemoryPrevious(before);
      await startBackend(FakeServer({'GET /app/config': (_) => ok(config(open: true))}), storage: storage, previous: previous);
      expect(Backend.on, isTrue);
      expect(Backend.session.signedIn, isFalse);
      expect(previous.login, isNotNull);

      await startBackend(FakeServer({'POST /customer/auth/exchange': (_) => ok(signedIn('new'))}), storage: storage, previous: previous);
      expect(Backend.session.signedIn, isTrue);
    });

    test('a session left by an earlier installation is not taken over', () async {
      final storage = MemoryStorage(session: saved('someone'));
      await startBackend(FakeServer({'GET /app/config': (_) => ok(config(open: true))}), storage: storage);
      expect(Backend.session.signedIn, isFalse);
      expect(storage.session, isNull);
    });

    test('after signing in by code, the old Supabase session never comes back', () async {
      final previous = MemoryPrevious(before);
      final server = FakeServer({
        'GET /app/config': (_) => ok(config(open: true)),
        'POST /customer/auth/otp/verify': (_) => ok(signedIn('new')),
        'POST /customer/auth/logout': (_) => ok(null),
      });
      await startBackend(server, previous: previous);
      await Backend.api.verifyCode('+201001234567', '123456');
      await Backend.api.signOut();
      await pumpEventQueue();
      expect(previous.login, isNull);
    });

    test('an open app moves when the backend opens, then Supabase is stopped', () async {
      var open = false;
      var stopped = 0;
      final server = FakeServer({
        'GET /app/config': (_) => ok(config(open: open)),
        'POST /customer/auth/exchange': (_) => ok(signedIn('new')),
      });
      await startBackend(server, previous: MemoryPrevious(before));
      Backend.maybe!.stopSupabase = () async => stopped++;
      await Backend.maybe!.check();
      expect((Backend.on, stopped), (false, 0));
      open = true;
      await Backend.maybe!.check();
      expect((Backend.on, stopped), (true, 1));
      expect(Backend.session.signedIn, isTrue);
    });
  });

  test('the session Supabase saved is read from where supabase_flutter keeps it', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final key = 'sb-${SupabaseConstants.supabaseHost.split('.').first}-auth-token';
    SharedPreferences.setMockInitialValues({
      key: jsonEncode({
        'access_token': 'x',
        'refresh_token': 'supabase-token',
        'user': {'phone': '201001234567', 'phone_confirmed_at': '2026-01-01T00:00:00Z', 'app_metadata': {'provider': 'apple'}},
      }),
    });
    const previous = SupabasePreviousSession();
    final login = (await previous.read())!;
    expect((login.refreshToken, login.phone, login.provider), ('supabase-token', '+201001234567', 'apple'));
    await previous.forget();
    expect(await previous.read(), isNull);
    expect((await SharedPreferences.getInstance()).containsKey(key), isFalse);
  });

  test('share links lead to the backend after the switch', () async {
    expect(DeepLinkService.buildShareUrl('br_1'), '${SupabaseConstants.shareBaseUrl}?id=br_1');
    await startBackend(FakeServer({}), storage: MemoryStorage(switched: true));
    final link = DeepLinkService.buildShareUrl('br_1');
    expect(link, '$address/s/br_1');
    expect(DeepLinkService().extractBranchId(Uri.parse(link)), 'br_1');
  });

  group('the version gate', () {
    test('works before the switch', () async {
      await startBackend(FakeServer({'GET /app/config': (_) => ok(config(minimum: '1.2.0'))}));
      expect(Backend.on, isFalse);
      expect(Backend.maybe!.gate.state.value, isA<GateUpdate>().having((s) => s.storeUrl, 'store', 'https://store.example/washup'));
    });

    test('lets the oldest supported version and an unknown one in', () async {
      for (final version in ['1.1.6', '1.1.6+21', '']) {
        await startBackend(FakeServer({'GET /app/config': (_) => ok(config(minimum: '1.1.6'))}), version: version);
        expect(Backend.maybe!.gate.state.value, isA<GateOpen>(), reason: version);
      }
    });

    test('compares numbers, not text', () {
      expect(ReleaseGate.compareVersions('1.10.0', '1.9.9'), isPositive);
      expect(ReleaseGate.compareVersions('1.1.6+21', '1.1.6'), 0);
      expect(ReleaseGate.compareVersions('1.1', '1.1.1'), isNegative);
    });

    test('a request refused with 426 or for maintenance closes the app until the configuration says otherwise', () async {
      Object? maintenance = {'ar': 'صيانة', 'en': 'Maintenance'};
      var minimum = '1.0.0';
      final server = FakeServer({
        'GET /app/config': (_) => ok(config(open: true, minimum: minimum, maintenance: maintenance)),
        'GET /customer/home': (_) => refused(maintenance == null ? 426 : 503, maintenance == null ? 'UPDATE_REQUIRED' : 'MAINTENANCE'),
      });
      await startBackend(server, storage: MemoryStorage(switched: true));
      final gate = Backend.maybe!.gate;
      await expectLater(Backend.api.open('/customer/home'), throwsA(anything));
      await pumpEventQueue();
      expect(gate.state.value, isA<GateMaintenance>().having((s) => s.text?.en, 'text', 'Maintenance'));

      maintenance = null;
      await gate.check();
      expect(gate.state.value, isA<GateOpen>());

      minimum = '2.0.0';
      await expectLater(Backend.api.open('/customer/home'), throwsA(anything));
      await pumpEventQueue();
      expect(gate.state.value, isA<GateUpdate>().having((s) => s.storeUrl, 'store', isNotNull));
    });
  });
}
