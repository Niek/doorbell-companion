import 'package:doorbell_companion/l10n/app_localizations.dart';
import 'package:doorbell_companion/main.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets(
    'doorbell name edits actions independently of the ringing switch',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 700);
      addTearDown(tester.view.reset);
      const channel = MethodChannel('doorbell_companion');
      final messenger = tester.binding.defaultBinaryMessenger;
      final bell = <String, Object>{
        'name': 'Front door',
        'cameraEntityId': 'camera.front',
        'enabled': false,
        'actionEntityIds': ['light.porch'],
      };
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'getDoorbellPreview') return null;
        if (call.method.startsWith('set')) calls.add(call);
        if (call.method == 'setDoorbellEnabled') {
          bell['enabled'] = call.arguments['enabled'] as bool;
        }
        return {
          'haConnected': true,
          'doorbells': [bell],
          'globalActionEntityIds': ['lock.gate'],
          'actions': [
            {'entityId': 'lock.gate', 'name': 'Gate'},
            {
              'entityId': 'light.porch',
              'name': 'Porch light with a very long label',
            },
          ],
        };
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
      expect(find.text('Gate'), findsOneWidget);
      expect(find.textContaining('Porch light'), findsOneWidget);
      expect(find.text('camera.front'), findsNothing);
      await tester.tap(find.text('Front door'));
      await tester.pumpAndSettle();
      expect(find.text('On all doorbells'), findsOneWidget);
      expect(calls, isEmpty);
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(calls.single.method, 'setDoorbellActions');
      expect(calls.single.arguments, {
        'cameraEntityId': 'camera.front',
        'actionEntityIds': ['light.porch'],
      });
      await tester.tap(find.byType(Switch).first);
      await tester.pumpAndSettle();
      expect(calls.last.method, 'setDoorbellEnabled');
      expect(calls.last.arguments, {
        'cameraEntityId': 'camera.front',
        'enabled': true,
      });
      expect(find.text('Actions for all doorbells'), findsOneWidget);
      await tester.tap(find.text('Actions for all doorbells'));
      await tester.pumpAndSettle();
      expect(find.text('On all doorbells'), findsNothing);
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(calls.last.arguments, {
        'cameraEntityId': '',
        'actionEntityIds': ['lock.gate'],
      });
    },
  );
}
