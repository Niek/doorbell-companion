import 'package:doorbell_companion/l10n/app_localizations.dart';
import 'package:doorbell_companion/main.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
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
