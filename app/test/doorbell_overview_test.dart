import 'dart:async';
import 'dart:io';

import 'package:doorbell_companion/l10n/app_localizations.dart';
import 'package:doorbell_companion/main.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  const channel = MethodChannel('doorbell_companion');
  late Map<String, Object> status;
  late List<String> requests;
  late List<String> views;
  late List<String> rings;
  late Future<Uint8List?> Function(String) preview;
  late Completer<void> ring;

  setUp(() {
    status = {
      'haConnected': true,
      'pushReady': true,
      'doorbells': [
        {'cameraEntityId': 'camera.front', 'name': 'Front door'},
        {'cameraEntityId': 'camera.side', 'name': 'Side gate'},
        {'cameraEntityId': 'camera.back', 'name': 'Back door', 'enabled': false},
      ],
    };
    requests = [];
    views = [];
    rings = [];
    preview = (_) async => null;
  });

  Future<void> start(WidgetTester tester, {double width = 390}) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    ring = Completer<void>();
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = Size(width, 850);
    addTearDown(tester.view.reset);
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      final camera = call.arguments?['camera'] as String?;
      switch (call.method) {
        case 'getDoorbellPreview':
          requests.add(camera!);
          return preview(camera);
        case 'testCall':
          views.add(camera!);
          return null;
        case 'testRemotePush':
          rings.add(camera!);
          await ring.future;
          return null;
        case 'getStatus':
        case 'refreshDoorbells':
          return status;
        default:
          fail('Unexpected call: ${call.method}');
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(const DoorbellCompanionApp());
    await tester.pump();
  }

  void resumeApp(WidgetTester tester) {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  }

  testWidgets('unsupported device languages fall back to English', (tester) async {
    tester.platformDispatcher.localesTestValue = const [Locale('zz')];
    addTearDown(tester.platformDispatcher.clearLocalesTestValue);
    await start(tester);
    await tester.pumpAndSettle();
    expect(find.text('Doorbells'), findsOneWidget);
  });

  for (final locale in AppLocalizations.supportedLocales) {
    testWidgets('doorbell controls and countdown use $locale on a narrow phone', (tester) async {
      tester.platformDispatcher.localesTestValue = [locale];
      addTearDown(tester.platformDispatcher.clearLocalesTestValue);
      status['doorbells'] = [
        {'cameraEntityId': 'camera.side', 'name': 'Side gate'},
      ];
      await start(tester, width: 320);
      await tester.pumpAndSettle();
      final context = tester.element(find.byType(HomeScreen));
      final l10n = AppLocalizations.of(context);
      expect(Localizations.localeOf(context), locale);
      expect(find.text(l10n.doorbells), findsOneWidget);
      expect(find.byTooltip(l10n.settings), findsOneWidget);
      expect(find.text('Side gate'), findsOneWidget);
      await tester.tap(find.text(l10n.viewLive));
      expect(views, ['camera.side']);
      await tester.tap(find.text(l10n.testRing));
      await tester.pump();
      expect(find.text(l10n.ringCountdown(3)), findsOneWidget);
      expect(rings, ['camera.side']);
      ring.complete();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('only enabled cameras load and each action targets its doorbell', (tester) async {
    await start(tester);
    await tester.pumpAndSettle();
    expect(requests, ['camera.front', 'camera.side']);
    expect(find.text('Ready for calls'), findsOneWidget);
    expect(find.text('Back door'), findsNothing);
    expect(find.text('Preview unavailable'), findsNWidgets(2));
    await tester.tapAt(tester.getCenter(find.text('Side gate')));
    await tester.tap(find.text('View live').first);
    expect(views, ['camera.side', 'camera.front']);
    await tester.tap(find.text('Test ring').last);
    await tester.pump();
    expect(find.text('Ring in 3s'), findsOneWidget);
    await tester.tap(find.text('Test ring'));
    await tester.pump(const Duration(seconds: 2));
    expect(find.text('Ring in 1s'), findsOneWidget);
    expect(rings, ['camera.side']);
    ring.complete();
    await tester.pumpAndSettle();
    expect(find.text('Test ring'), findsNWidgets(2));
    expect(requests, hasLength(2));
  });

  testWidgets('refreshes on demand and resume, ignoring late results for disabled cameras', (tester) async {
    final pending = Completer<Uint8List?>();
    preview = (camera) async => camera == 'camera.front' ? pending.future : null;
    await start(tester);
    expect(find.text('Loading preview…'), findsOneWidget);
    final controller = tester.widget<HomeScreen>(find.byType(HomeScreen)).controller;
    await controller.refreshStatus();
    expect(requests, hasLength(2));
    status['doorbells'] = [
      {'cameraEntityId': 'camera.side', 'name': 'Side gate'},
    ];
    await controller.refreshStatus();
    pending.complete(Uint8List(1));
    await tester.pumpAndSettle();
    expect(find.text('Front door'), findsNothing);
    await tester.tap(find.byTooltip('Refresh previews'));
    await tester.pumpAndSettle();
    expect(requests, ['camera.front', 'camera.side', 'camera.side']);
    resumeApp(tester);
    await tester.pumpAndSettle();
    expect(requests, hasLength(4));
    await tester.drag(find.byType(ListView), const Offset(0, 400));
    await tester.pumpAndSettle();
    expect(requests, hasLength(5));
  });

  Future<void> finishDecoding(WidgetTester tester, {bool keepVisible = false}) async {
    final controller = tester.widget<HomeScreen>(find.byType(HomeScreen)).controller;
    // Image decoding runs outside the test binding's simulated clock.
    for (var i = 0; i < 100 && controller.loadingPreviews; i++) {
      if (keepVisible) {
        expect(find.text('Loading preview…'), findsNothing);
        expect(find.byType(LinearProgressIndicator), findsNothing);
        expect(tester.widget<RawImage>(find.byType(RawImage)).image, isNotNull);
      }
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    expect(controller.loadingPreviews, isFalse);
    await tester.pumpAndSettle();
  }

  testWidgets('renders a timestamp for valid images and handles invalid images independently', (
    tester,
  ) async {
    final png = File('assets/icon/app_logo.png').readAsBytesSync();
    preview = (camera) async => camera == 'camera.front' ? png : Uint8List(3);
    await start(tester);
    await finishDecoding(tester);
    expect(find.textContaining('Updated at'), findsOneWidget);
    expect(find.text('Preview unavailable'), findsOneWidget);
    await tester.tapAt(tester.getCenter(find.byType(RawImage).first));
    expect(views, ['camera.front']);
  });

  testWidgets('refresh keeps the previous frame until a valid replacement is ready', (tester) async {
    status['doorbells'] = [
      {'cameraEntityId': 'camera.front', 'name': 'Front door'},
    ];
    final png = File('assets/icon/app_logo.png').readAsBytesSync();
    preview = (_) async => png;
    await start(tester);
    await finishDecoding(tester);
    ImageProvider displayed() => tester.widget<Image>(find.byType(Image)).image;
    final first = displayed();
    final next = Completer<Uint8List?>();
    preview = (_) => next.future;
    await tester.tap(find.byTooltip('Refresh previews'));
    await tester.pump();
    expect(displayed(), same(first));
    next.complete(Uint8List.fromList(png));
    await tester.pump();
    await finishDecoding(tester, keepVisible: true);
    expect(displayed(), isNot(same(first)));
    final lastGood = displayed();
    for (final failure in [null, Uint8List(3)]) {
      preview = (_) async => failure;
      await tester.tap(find.byTooltip('Refresh previews'));
      await tester.pump();
      await finishDecoding(tester, keepVisible: true);
      expect(displayed(), same(lastGood));
      expect(find.textContaining('Refresh failed'), findsOneWidget);
    }

    preview = (_) async => png;
    resumeApp(tester);
    await tester.pump();
    await finishDecoding(tester, keepVisible: true);
    expect(displayed(), isNot(same(lastGood)));
    expect(find.textContaining('Refresh failed'), findsNothing);
  });

  testWidgets('large text and long names keep both actions accessible', (tester) async {
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    status['doorbells'] = [
      {'cameraEntityId': 'camera.side', 'name': 'Side gate at the far end of the driveway'},
    ];
    await start(tester, width: 320);
    await tester.pumpAndSettle();
    expect(
      tester.getBottomLeft(find.text('View live')).dy,
      lessThan(tester.getTopLeft(find.text('Test ring')).dy),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('small screens retain live access when push is unavailable', (tester) async {
    status['pushReady'] = false;
    status['pushError'] = 'Check connection';
    await start(tester, width: 320);
    await tester.pumpAndSettle();
    expect(find.text('Call registration failed'), findsOneWidget);
    await tester.tap(find.text('Test ring').first);
    await tester.tap(find.text('View live').first);
    expect(rings, isEmpty);
    expect(views, ['camera.front']);
  });
}
