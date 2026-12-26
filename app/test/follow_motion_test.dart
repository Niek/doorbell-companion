import 'package:doorbell_companion/l10n/app_localizations.dart';
import 'package:doorbell_companion/main.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('settings errors preserve native details and resolve fallbacks in the current locale', (tester) async {
    const channel = MethodChannel('doorbell_companion');
    final messenger = tester.binding.defaultBinaryMessenger;
    String? detail;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getStatus') return {'haConnected': true};
      throw PlatformException(code: 'save_failed', message: detail);
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final controller = DoorbellCompanionController();
    addTearDown(controller.dispose);

    final fallback = (await controller.setFollowMotion(true))!;
    for (final locale in AppLocalizations.supportedLocales) {
      final l10n = lookupAppLocalizations(locale);
      expect(fallback(l10n), l10n.updateVideoFailed);
    }
    detail = 'Home Assistant unavailable';
    final error = (await controller.setFollowMotion(true))!;
    expect(error(lookupAppLocalizations(const Locale('en'))), detail);
  });

  testWidgets('Follow motion defaults off and uses the local video setting', (
    tester,
  ) async {
    const channel = MethodChannel('doorbell_companion');
    final messenger = tester.binding.defaultBinaryMessenger;
    final status = <String, Object>{'haConnected': true};
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      if (call.method == 'setFollowMotion') {
        status['followMotion'] = call.arguments['enabled'] as bool;
      }
      return status;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final controller = DoorbellCompanionController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: SettingsScreen(controller: controller),
      ),
    );
    await tester.pumpAndSettle();
    final tile = find.widgetWithText(SwitchListTile, 'Follow motion');
    expect(tester.widget<SwitchListTile>(tile).value, isFalse);
    for (final enabled in [true, false]) {
      await tester.tap(tile);
      await tester.pumpAndSettle();
      expect(status['followMotion'], enabled);
      expect(tester.widget<SwitchListTile>(tile).value, enabled);
    }
    expect(calls, ['getStatus', 'setFollowMotion', 'setFollowMotion']);
  });
}
