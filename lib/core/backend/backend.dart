import 'dart:async';
import 'dart:developer' as dev;

import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart' show AuthChangeEvent;

import 'backend_client.dart';
import 'backend_events.dart';
import 'backend_session.dart';
import 'backend_storage.dart';
import 'release_gate.dart';

/// The WashUp backend that replaces Supabase, behind a switch that is off by default.
///
/// - Built without `--dart-define=WASHUP_API_URL=https://…`: nothing here runs and the app talks to Supabase as before.
/// - Built with it: the app asks the backend for its configuration. While that says `open: false` (or cannot be read)
///   the app stays on Supabase; the first `open: true` moves this phone to the backend for good.
class Backend with WidgetsBindingObserver {
  Backend._(this.address, this._storage, this._previous, this.client, this.gate);

  static const buildAddress = String.fromEnvironment('WASHUP_API_URL');

  /// How long the app start may wait for the configuration and for the saved Supabase session to be exchanged.
  static const _configTimeout = Duration(seconds: 3);
  static const _exchangeTimeout = Duration(seconds: 6);
  static const _checkEvery = Duration(minutes: 1);

  static Backend? _instance;

  /// Null when the app was built without an address.
  static Backend? get maybe => _instance;

  /// Whether this phone uses the backend. Everything that calls a server asks this first.
  static bool get on => _instance?.switched.value ?? false;

  static BackendClient get api => _instance!.client;
  static BackendSession get session => _instance!.client.session;

  final String address;
  final BackendStorage _storage;
  final PreviousSession _previous;
  final BackendClient client;
  final ReleaseGate gate;
  final switched = ValueNotifier<bool>(false);
  late final events = BackendEvents(client);

  /// Stops Supabase when the phone is moved while the app is open.
  Future<void> Function()? stopSupabase;
  DateTime _checkedAt = DateTime.fromMillisecondsSinceEpoch(0);
  Future<void>? _checking;

  /// Runs before Supabase starts, so a phone that has moved never calls it.
  static Future<void> start({
    required String platform,
    required Future<String> Function() version,
    String address = buildAddress,
    BackendStorage storage = const PhoneStorage(),
    PreviousSession previous = const SupabasePreviousSession(),
    http.Client? httpClient,
  }) async {
    _instance = null;
    final base = address.trim().replaceFirst(RegExp(r'/+$'), '');
    if (base.isEmpty) return;
    String own;
    try {
      own = await version();
    } catch (e) {
      dev.log('[Backend] app version unknown: $e');
      own = '';
    }
    final gate = ReleaseGate(version: own);
    final client = BackendClient(
      address: base,
      session: BackendSession(storage),
      gate: gate,
      version: own,
      platform: platform,
      httpClient: httpClient,
    );
    final backend = Backend._(base, storage, previous, client, gate);
    gate.load = client.release;
    client.session.changes.listen((change) {
      // Once somebody signed in here, the session Supabase saved is history: it must not come back after they sign out.
      if (change.event == AuthChangeEvent.signedIn) unawaited(previous.forget());
      if (change.event == AuthChangeEvent.signedOut) backend.events.stop();
    });
    _instance = backend;
    await backend._begin();
  }

  Future<void> _begin() async {
    if (await _storage.isSwitched()) {
      await client.session.restore();
      switched.value = true;
      unawaited(gate.check());
      await _exchange();
    } else {
      final open = await gate.check().timeout(_configTimeout, onTimeout: () => false);
      if (open) await _switch();
    }
    _checkedAt = DateTime.now();
  }

  /// Follows the app coming back to the front, where phones keep it for days.
  void watch() => WidgetsBinding.instance.addObserver(this);

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && DateTime.now().difference(_checkedAt) > _checkEvery) unawaited(check());
  }

  /// Reads the configuration again, and moves an open app that is still on Supabase.
  Future<void> check() => _checking ??= _check().whenComplete(() => _checking = null);

  Future<void> _check() async {
    _checkedAt = DateTime.now();
    final open = await gate.check();
    if (!open || switched.value) return;
    await _switch();
    await stopSupabase?.call();
    client.session.announce();
  }

  Future<void> _switch() async {
    // A session left in the keychain by an earlier installation is not this person's.
    await client.session.forget();
    await _storage.setSwitched();
    await _exchange();
    switched.value = true;
    dev.log('[Backend] this phone now uses $address');
  }

  /// Turns the session saved by Supabase into one of ours, once, so nobody has to sign in again. Refused: the person
  /// signs in. Not reachable: it is kept and tried again at the next start.
  Future<void> _exchange() async {
    if (client.session.signedIn) return;
    final before = await _previous.read();
    if (before == null) return;
    try {
      await client.exchange(before).timeout(_exchangeTimeout);
      await _previous.forget();
    } on BackendRefusal catch (e) {
      dev.log('[Backend] saved session refused: ${e.message}');
      await _previous.forget();
    } catch (e) {
      dev.log('[Backend] saved session not exchanged yet: $e');
    }
  }

  @visibleForTesting
  static void reset() {
    _instance?.events.stop();
    _instance = null;
  }
}
