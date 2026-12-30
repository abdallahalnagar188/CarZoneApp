import 'package:flutter/material.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:washup/commons/models/localized_text.dart';
import 'package:washup/core/backend/gate_screen.dart';
import 'package:washup/core/backend/release_gate.dart';
import 'package:washup/core/local/app_translation.dart';

import 'support.dart';

void main() {
  Future<ReleaseGate> open(WidgetTester tester, String language, Map<String, dynamic> Function() answer) async {
    final gate = ReleaseGate(version: '1.1.6')..load = () async => answer();
    await tester.pumpWidget(ScreenUtilInit(
      designSize: const Size(390, 844),
      builder: (_, __) => GetMaterialApp(
        translations: AppTranslations(),
        locale: Locale(language),
        home: const Text('the app'),
        builder: (_, child) => GateOverlay(gate: gate, child: child!),
      ),
    ));
    return gate;
  }

  testWidgets('an old version sees only the way to the store', (tester) async {
    final gate = await open(tester, 'en', () => config(minimum: '2.0.0'));
    expect(find.text('Update now'), findsNothing);
    await gate.check();
    await tester.pump();
    expect(find.text('Update the app'), findsOneWidget);
    expect(find.text('Update now'), findsOneWidget);
    expect(find.text('Retry'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('maintenance shows our own words, and Retry opens the app when it is over', (tester) async {
    Object? maintenance = const LocalizedText('بنحسّن الخدمة', 'Working on it').toJson();
    final gate = await open(tester, 'ar', () => config(maintenance: maintenance));
    await gate.check();
    await tester.pump();
    expect(find.text('سنعود بعد قليل'), findsOneWidget);
    expect(find.text('بنحسّن الخدمة'), findsOneWidget);
    maintenance = null;
    await tester.tap(find.text('إعادة المحاولة'));
    await tester.pumpAndSettle();
    expect(find.text('سنعود بعد قليل'), findsNothing);
    expect(find.text('the app'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}
