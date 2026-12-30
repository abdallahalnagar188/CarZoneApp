import 'dart:async';
import 'dart:convert';
import 'dart:developer' as dev;
import 'dart:math';

import '../network/api_call.dart';
import 'backend_client.dart';

/// Live changes to the customer's orders over one open connection (server-sent events), instead of Supabase realtime.
/// Only says what changed; the app then reads it.
class BackendEvents {
  BackendEvents(this._client, {this.delays = const [1, 2, 5, 10, 30]});

  final BackendClient _client;

  /// Seconds to wait before each new attempt; the last one repeats.
  final List<int> delays;

  /// The server writes at least every 25 seconds; longer silence means the connection is gone.
  static const _silence = Duration(seconds: 60);

  void Function(String kind, String id)? _onChange;
  void Function()? _onReconnected;
  StreamSubscription<String>? _lines;
  Timer? _retry;
  Timer? _watchdog;
  int _attempt = 0;
  int _run = 0;
  bool _wasConnected = false;
  bool _connected = false;

  bool get connected => _connected;

  /// [onReconnected] runs after a gap: what changed meanwhile was not sent.
  void start({required void Function(String kind, String id) onChange, required void Function() onReconnected}) {
    _onChange = onChange;
    _onReconnected = onReconnected;
    if (_run != 0) return;
    _wasConnected = false;
    _attempt = 0;
    _connect();
  }

  void stop() {
    _run = 0;
    _close();
  }

  /// The network is back: do not wait for the next attempt.
  void wake() {
    if (_run == 0 || _connected) return;
    _attempt = 0;
    _connect();
  }

  static int _runs = 0;

  Future<void> _connect() async {
    _close();
    final run = _run = ++_runs;
    try {
      final reply = await _client.stream('/customer/events');
      if (run != _run) {
        unawaited(reply.stream.listen(null).cancel());
        return;
      }
      _alive(run);
      var event = '';
      _lines = reply.stream.transform(utf8.decoder).transform(const LineSplitter()).listen(
        (line) {
          _alive(run);
          if (line.startsWith('event:')) event = line.substring(6).trim();
          if (line.startsWith('data:')) _handle(event, line.substring(5).trim());
        },
        onError: (Object e) => _lost(run, e),
        onDone: () => _lost(run, null),
        cancelOnError: true,
      );
    } catch (e) {
      _lost(run, e);
    }
  }

  void _handle(String event, String data) {
    if (event == 'ready') {
      _connected = true;
      _attempt = 0;
      if (_wasConnected) _onReconnected?.call();
      _wasConnected = true;
    } else if (event == 'change') {
      try {
        final json = jsonDecode(data) as Map;
        _onChange?.call('${json['kind']}', '${json['id']}');
      } catch (e) {
        dev.log('[BackendEvents] not understood: $e');
      }
    }
  }

  void _alive(int run) {
    _watchdog?.cancel();
    _watchdog = Timer(_silence, () => _lost(run, 'silence'));
  }

  void _lost(int run, Object? error) {
    if (run != _run) return;
    _close();
    // The session has ended: the sign-in starts it again.
    if (error is ApiException && error.type == ApiErrorType.unauthorized) return stop();
    // A suspended account may not listen; asking every few seconds would not change that.
    final refused = error is BackendRefusal;
    final seconds = refused ? 300 : delays[min(_attempt++, delays.length - 1)];
    dev.log('[BackendEvents] connection ended (${error ?? 'closed'}), again in $seconds s');
    _retry = Timer(Duration(milliseconds: seconds * 1000 + Random().nextInt(500)), _connect);
  }

  void _close() {
    _connected = false;
    _retry?.cancel();
    _watchdog?.cancel();
    unawaited(_lines?.cancel());
    _lines = null;
  }
}
