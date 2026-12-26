import 'package:doorbell_companion/l10n/app_localizations.dart';
import 'package:doorbell_companion/main.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _gate = ActionItem(entityId: 'lock.gate', name: 'Gate');
const _porch = ActionItem(entityId: 'light.porch', name: 'Porch light');

void main() {
  ActionPickerResult? result;
  var closed = false;

  Future<void> open(
    WidgetTester tester, {
    List<ActionItem> actions = const [_gate, _porch],
    List<String> selected = const [],
    List<String> shared = const [],
    bool showLockScreen = false,
    Map<String, String> savedIcons = const {},
    Set<String> savedLockScreen = const {},
    Size size = const Size(390, 850),
  }) async {
    result = null;
    closed = false;
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async {
                result = await Navigator.of(context).push<ActionPickerResult>(
                  MaterialPageRoute(
                    fullscreenDialog: true,
                    builder: (_) => ActionPickerPage(
                      title: 'Front',
                      actions: actions,
                      selected: selected,
                      shared: shared,
                      showLockScreen: showLockScreen,
                      savedIcons: savedIcons,
                      savedLockScreen: savedLockScreen,
                    ),
                  ),
                );
                closed = true;
              },
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  testWidgets('a script uses its Home Assistant icon until overridden and again after reset', (tester) async {
    const glyph = '\u{f00e6}';
    final script = ActionItem.fromMap({'entityId': 'script.message', 'name': 'Message', 'mdiGlyph': glyph});
    await open(tester, actions: [script], selected: [script.entityId]);
    expect(find.text(glyph), findsOneWidget);
    expect(find.byIcon(Icons.play_arrow), findsNothing);
    await tester.tap(find.byTooltip('Choose icon'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('bell'));
    await tester.pumpAndSettle();
    expect(find.text(glyph), findsNothing);
    expect(find.byIcon(actionIcons['bell']!), findsOneWidget);
    await tester.tap(find.byTooltip('Choose icon'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Default'));
    await tester.pumpAndSettle();
    expect(find.text(glyph), findsOneWidget);
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(result!.options, isEmpty);
  });

  testWidgets('automations can be filtered and saved as toggle actions', (tester) async {
    const automation = ActionItem(entityId: 'automation.porch_lights', name: 'Porch lights');
    await open(tester, actions: [automation, _gate]);
    await tester.tap(find.text('automation'));
    await tester.pumpAndSettle();
    expect(find.text('Gate'), findsNothing);
    expect(find.text('Enable or disable · automation.porch_lights'), findsOneWidget);
    expect(find.byIcon(Icons.power_settings_new), findsOneWidget);
    await tester.tap(find.text('Porch lights'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(result!.ids, [automation.entityId]);
  });

  testWidgets('shared actions are visible but never copied into local choices', (tester) async {
    await open(tester, shared: ['lock.gate', 'script.gone'], showLockScreen: true);
    expect(find.text('On all doorbells'), findsOneWidget);
    expect(find.text('script.gone'), findsOneWidget);
    expect(tester.widget<ListTile>(find.widgetWithText(ListTile, 'Gate')).enabled, isFalse);
    expect(find.byType(Checkbox), findsOneWidget);
    await tester.tap(find.text('Porch light'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(result!.ids, ['light.porch']);
    expect(result!.options, isEmpty);
  });

  testWidgets('a local choice that was later shared can still be removed', (tester) async {
    await open(
      tester,
      actions: [const ActionItem(entityId: 'lock.gate', name: 'Gate', lockScreen: true)],
      selected: ['lock.gate'],
      shared: ['lock.gate'],
      showLockScreen: true,
    );
    expect(find.textContaining('also on all doorbells'), findsOneWidget);
    await tester.tap(find.text('Allow on lock screen'));
    await tester.pump();
    await tester.tap(find.text('Gate'));
    await tester.pump();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(result!.ids, isEmpty);
    expect(result!.options, {'lock.gate': const ActionOptions()});
  });

  testWidgets('a saved action missing from Home Assistant stays visible and removable', (tester) async {
    await open(tester, selected: ['lock.gate', 'script.gone']);

    expect(find.textContaining('Not found in Home Assistant'), findsOneWidget);

    // Saving without touching it keeps the choice.
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(result!.ids, ['lock.gate', 'script.gone']);

    // Deselecting it removes it on purpose.
    await open(tester, selected: ['lock.gate', 'script.gone']);
    await tester.tap(find.text('script.gone'));
    await tester.pump();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(result!.ids, ['lock.gate']);
  });

  testWidgets('icon changes are only returned when saving, never when closing', (tester) async {
    await open(tester, selected: ['lock.gate']);
    await tester.tap(find.byTooltip('Choose icon').first);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('key'));
    await tester.pumpAndSettle();

    await tester.tap(find.byType(CloseButton));
    await tester.pumpAndSettle();
    expect(closed, isTrue);
    expect(result, isNull);

    await open(tester, selected: ['lock.gate']);
    await tester.tap(find.byTooltip('Choose icon').first);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('key'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(result!.options, {'lock.gate': const ActionOptions(icon: 'key')});
  });

  testWidgets('search, type and selected filters narrow the list while keeping selections', (tester) async {
    await open(tester, selected: ['lock.gate']);

    await tester.enterText(find.byType(TextField), 'porch');
    await tester.pump();
    expect(find.text('Porch light'), findsOneWidget);
    expect(find.text('Gate'), findsNothing);

    await tester.enterText(find.byType(TextField), '');
    await tester.tap(find.widgetWithText(ChoiceChip, 'light'));
    await tester.pump();
    expect(find.text('Gate'), findsNothing);
    await tester.tap(find.text('Porch light'));
    await tester.pump();

    await tester.tap(find.widgetWithText(ChoiceChip, 'light'));
    await tester.tap(find.textContaining('Selected ('));
    await tester.pump();
    expect(find.text('Gate'), findsOneWidget);
    expect(find.text('Porch light'), findsOneWidget);

    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(result!.ids, ['lock.gate', 'light.porch']);
  });

  testWidgets('lock-screen access is opt-in per action and only offered when asked for', (tester) async {
    await open(tester, selected: ['lock.gate']);
    expect(find.text('Allow on lock screen'), findsNothing);
    await tester.tap(find.byType(CloseButton));
    await tester.pumpAndSettle();

    await open(tester, selected: ['lock.gate'], showLockScreen: true);
    expect(find.text('Allow on lock screen'), findsOneWidget);
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(result!.options, isEmpty);

    await open(tester, selected: ['lock.gate'], showLockScreen: true);
    await tester.tap(find.text('Allow on lock screen'));
    await tester.pump();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(result!.options, {'lock.gate': const ActionOptions(lockScreen: true)});
  });

  testWidgets('saving one scope never rewrites lock-screen access chosen in another', (tester) async {
    // The gate was allowed on the lock screen from Front, and is not one of the actions for all doorbells.
    const allowedGate = ActionItem(entityId: 'lock.gate', name: 'Gate', lockScreen: true);

    // All doorbells: saved without changes.
    await open(tester, actions: const [allowedGate, _porch], selected: ['light.porch'], showLockScreen: true);
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(result!.ids, ['light.porch']);
    expect(result!.options, isEmpty);

    // All doorbells: selecting and deselecting the gate is not an edit of its permission either.
    await open(tester, actions: const [allowedGate, _porch], selected: ['light.porch'], showLockScreen: true);
    await tester.tap(find.text('Gate'));
    await tester.pump();
    await tester.tap(find.text('Gate'));
    await tester.pump();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(result!.options, isEmpty);

    // Front: saved without changes keeps it, and only an explicit switch off revokes it.
    await open(tester, actions: const [allowedGate, _porch], selected: ['lock.gate'], showLockScreen: true);
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(result!.options, isEmpty);

    await open(tester, actions: const [allowedGate, _porch], selected: ['lock.gate'], showLockScreen: true);
    await tester.tap(find.text('Allow on lock screen'));
    await tester.pump();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(result!.options, {'lock.gate': const ActionOptions()});
  });

  testWidgets('deselecting an action keeps an explicit revocation but drops a new grant', (tester) async {
    for (final allowed in [true, false]) {
      await open(
        tester,
        actions: [ActionItem(entityId: 'lock.gate', name: 'Gate', lockScreen: allowed)],
        selected: ['lock.gate'],
        showLockScreen: true,
      );
      await tester.tap(find.text('Allow on lock screen'));
      await tester.pump();
      await tester.tap(find.text('Gate'));
      await tester.pump();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(result!.ids, isEmpty);
      expect(result!.options, {if (allowed) 'lock.gate': const ActionOptions()});
    }
  });

  testWidgets('options of an action missing from Home Assistant are loaded and saved', (tester) async {
    await open(
      tester,
      selected: ['script.gone'],
      showLockScreen: true,
      savedIcons: {'script.gone': 'garage'},
      savedLockScreen: {'script.gone'},
    );
    expect(find.byIcon(actionIcons['garage']!), findsOneWidget);
    final allowed = tester.widget<SwitchListTile>(find.widgetWithText(SwitchListTile, 'Allow on lock screen'));
    expect(allowed.value, isTrue);

    // Unchanged options are not rewritten.
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(result!.options, isEmpty);

    // Edits are returned for the missing entity like for any other.
    await open(
      tester,
      selected: ['script.gone'],
      showLockScreen: true,
      savedIcons: {'script.gone': 'garage'},
      savedLockScreen: {'script.gone'},
    );
    // The missing entity is listed after the ones Home Assistant reports.
    await tester.tap(find.byTooltip('Choose icon').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('key'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Allow on lock screen'));
    await tester.pump();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(result!.options, {'script.gone': const ActionOptions(icon: 'key')});
  });

  test('saved options are read for every entity, including missing ones', () {
    final status = AppStatus.fromMap({
      'actionIcons': {'script.gone': 'garage'},
      'lockScreenEntityIds': ['script.gone'],
    });
    expect(status.actionIcons, {'script.gone': 'garage'});
    expect(status.lockScreenEntityIds, {'script.gone'});
  });

  testWidgets('results stay visible on a small screen with the keyboard open', (tester) async {
    await open(tester, selected: ['lock.gate'], size: const Size(360, 640));
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    addTearDown(tester.view.resetViewInsets);
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.text('Gate'), findsOneWidget);
  });

  test('the platform channel call used to save options keeps its arguments', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = MethodChannel('doorbell_companion');
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return {'haConnected': true};
    });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null),
    );
    final controller = DoorbellCompanionController();
    addTearDown(controller.dispose);
    await controller.setActionOptions('lock.gate', icon: 'key', lockScreen: true);
    final call = calls.lastWhere((c) => c.method == 'setActionOptions');
    expect(call.arguments, {'entityId': 'lock.gate', 'icon': 'key', 'lockScreen': true});
  });
}
