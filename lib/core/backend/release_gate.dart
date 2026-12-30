import 'dart:developer' as dev;

import 'package:flutter/foundation.dart';

import '../../commons/models/localized_text.dart';

/// What stands between the person and the app.
sealed class GateState {
  const GateState();
}

class GateOpen extends GateState {
  const GateOpen();
}

class GateUpdate extends GateState {
  final String? storeUrl;

  const GateUpdate(this.storeUrl);
}

class GateMaintenance extends GateState {
  final LocalizedText? text;

  const GateMaintenance(this.text);
}

/// Asks the backend which versions still work and whether the service is closed for maintenance. It works before the phone
/// moves to the backend, so a version with it can be in people's hands long before it is needed.
class ReleaseGate {
  ReleaseGate({required this.version});

  /// This app's version, e.g. 1.1.4; empty when it is not known, which never blocks.
  final String version;

  /// Reads the configuration (`/app/config`).
  late Future<Map<String, dynamic>> Function() load;

  final state = ValueNotifier<GateState>(const GateOpen());
  Future<bool>? _checking;

  /// Returns whether the backend is open to customers. False, and nothing changes, when it cannot be read.
  Future<bool> check() => _checking ??= _check().whenComplete(() => _checking = null);

  Future<bool> _check() async {
    try {
      final config = await load();
      state.value = _stateOf(config);
      return config['open'] == true;
    } catch (e) {
      dev.log('[ReleaseGate] configuration not read: $e');
      return false;
    }
  }

  GateState _stateOf(Map<String, dynamic> config) {
    final maintenance = config['maintenance'];
    if (maintenance is Map) return GateMaintenance(LocalizedText.fromJson(maintenance));
    final minimum = config['minimum_version']?.toString() ?? '';
    if (version.isNotEmpty && minimum.isNotEmpty && compareVersions(version, minimum) < 0) return GateUpdate(config['store_url']?.toString());
    return const GateOpen();
  }

  /// A request was refused for the version or for maintenance: close now, then read the text or the store link.
  Future<void> refused({required bool update}) async {
    if (update ? state.value is! GateUpdate : state.value is! GateMaintenance) {
      state.value = update ? const GateUpdate(null) : const GateMaintenance(null);
      await check();
    }
  }

  /// Negative when [a] is older than [b]. A build number after "+" is ignored.
  static int compareVersions(String a, String b) {
    List<int> parts(String v) => [for (final n in v.split('+').first.split('.')) int.tryParse(n) ?? 0];
    final (x, y) = (parts(a), parts(b));
    for (var i = 0; i < 3; i++) {
      final difference = (i < x.length ? x[i] : 0) - (i < y.length ? y[i] : 0);
      if (difference != 0) return difference;
    }
    return 0;
  }
}
