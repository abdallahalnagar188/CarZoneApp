import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:get/get.dart';
import 'package:iconsax/iconsax.dart';
import 'package:url_launcher/url_launcher.dart';

import 'backend.dart';
import 'release_gate.dart';

/// Covers the whole app while this version is too old or the service is closed for maintenance. Shows only [child] in an
/// app built without the backend's address.
class GateOverlay extends StatelessWidget {
  final Widget child;
  final ReleaseGate? gate;

  const GateOverlay({super.key, required this.child, this.gate});

  @override
  Widget build(BuildContext context) {
    final gate = this.gate ?? Backend.maybe?.gate;
    if (gate == null) return child;
    return ValueListenableBuilder<GateState>(
      valueListenable: gate.state,
      child: child,
      builder: (context, state, child) => Stack(
        children: [
          ExcludeSemantics(excluding: state is! GateOpen, child: child),
          if (state is! GateOpen) Positioned.fill(child: _GateScreen(state: state, retry: Backend.maybe?.check ?? gate.check)),
        ],
      ),
    );
  }
}

class _GateScreen extends StatefulWidget {
  final GateState state;
  final Future<void> Function() retry;

  const _GateScreen({required this.state, required this.retry});

  @override
  State<_GateScreen> createState() => _GateScreenState();
}

class _GateScreenState extends State<_GateScreen> {
  Timer? _again;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    // Opens by itself soon after the maintenance ends.
    _again = Timer.periodic(const Duration(seconds: 60), (_) => _retry());
  }

  @override
  void dispose() {
    _again?.cancel();
    super.dispose();
  }

  Future<void> _retry() async {
    if (_busy) return;
    setState(() => _busy = true);
    await widget.retry();
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final state = widget.state;
    final update = state is GateUpdate;
    final storeUrl = state is GateUpdate ? state.storeUrl : null;
    final own = state is GateMaintenance ? state.text?.value ?? '' : '';
    return Material(
      color: theme.scaffoldBackgroundColor,
      child: SafeArea(
        child: Padding(
          padding: EdgeInsets.all(24.w),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(update ? Iconsax.refresh_circle : Iconsax.setting_2, size: 64.sp, color: theme.colorScheme.primary),
              SizedBox(height: 20.h),
              Text((update ? 'gate.update.t' : 'gate.maintenance.t').tr, textAlign: TextAlign.center, style: theme.textTheme.titleLarge),
              SizedBox(height: 10.h),
              Text(
                own.isNotEmpty ? own : (update ? 'gate.update.d' : 'gate.maintenance.d').tr,
                textAlign: TextAlign.center,
                style: theme.textTheme.bodyMedium,
              ),
              SizedBox(height: 28.h),
              if (storeUrl != null)
                ElevatedButton(
                  onPressed: () => launchUrl(Uri.parse(storeUrl), mode: LaunchMode.externalApplication),
                  child: Text('gate.update.cta'.tr),
                ),
              if (!update)
                ElevatedButton(onPressed: _busy ? null : _retry, child: Text('error.retry'.tr)),
            ],
          ),
        ),
      ),
    );
  }
}
