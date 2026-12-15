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
    bool showLockScreen = false,
    Size size = const Size(390, 850),
  }) async {
    result = null;
    closed = false;
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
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
                      showLockScreen: showLockScreen,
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

  testWidgets('a saved action missing from Home Assistant stays visible and removable', (tester) async {
    await open(tester, selected: ['lock.gate', 'script.gone']);

    expect(find.textContaining('not found in Home Assistant'), findsOneWidget);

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
    expect(result!.icons['lock.gate'], 'key');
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
    expect(result!.lockScreen, isEmpty);

    await open(tester, selected: ['lock.gate'], showLockScreen: true);
    await tester.tap(find.text('Allow on lock screen'));
    await tester.pump();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(result!.lockScreen, {'lock.gate'});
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
