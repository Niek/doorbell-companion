import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

const _appName = 'Doorbell Companion';

void main() => runApp(const DoorbellCompanionApp());

class DoorbellItem {
  const DoorbellItem({
    required this.cameraEntityId,
    required this.name,
    required this.enabled,
    this.actionEntityIds = const [],
  });

  final String cameraEntityId;
  final String name;
  final bool enabled;

  /// Home Assistant entities shown as buttons during calls from this doorbell.
  final List<String> actionEntityIds;

  factory DoorbellItem.fromMap(Map<Object?, Object?> map) => DoorbellItem(
    cameraEntityId: (map['cameraEntityId'] as String?) ?? '',
    name: (map['name'] as String?) ?? 'Doorbell',
    enabled: map['enabled'] != false,
    actionEntityIds: ((map['actionEntityIds'] as List<Object?>?) ?? const []).whereType<String>().toList(),
  );
}

/// A Home Assistant entity that can be triggered from the call screen.
class ActionItem {
  const ActionItem({required this.entityId, required this.name, this.icon});

  final String entityId;
  final String name;

  /// Icon key chosen by the user, or null for the default of the entity's type.
  final String? icon;

  String get domain => entityId.split('.').first;

  /// The icon shown for this action: the chosen one, else the default for its type.
  IconData get iconData => actionIcons[icon] ?? actionIcons[_defaultActionIcons[domain] ?? 'touch']!;

  factory ActionItem.fromMap(Map<Object?, Object?> map) => ActionItem(
    entityId: (map['entityId'] as String?) ?? '',
    name: (map['name'] as String?) ?? (map['entityId'] as String?) ?? '',
    icon: map['icon'] as String?,
  );
}

/// Icons offered for call-screen actions. Keys match the native Android and iOS icon sets.
const actionIcons = <String, IconData>{
  'lock_open': Icons.lock_open,
  'lock': Icons.lock_outline,
  'key': Icons.vpn_key_outlined,
  'door': Icons.door_front_door_outlined,
  'garage': Icons.garage_outlined,
  'gate': Icons.vertical_align_top,
  'light': Icons.lightbulb_outline,
  'power': Icons.power_settings_new,
  'play': Icons.play_arrow,
  'touch': Icons.touch_app_outlined,
  'bell': Icons.notifications_outlined,
  'home': Icons.home_outlined,
};

const _defaultActionIcons = <String, String>{
  'lock': 'lock_open',
  'cover': 'gate',
  'light': 'light',
  'switch': 'power',
  'script': 'play',
};

class DiscoveredInstance {
  const DiscoveredInstance({
    required this.name,
    required this.url,
    required this.version,
  });

  final String name;
  final String url;
  final String version;

  factory DiscoveredInstance.fromMap(Map<Object?, Object?> map) => DiscoveredInstance(
    name: (map['name'] as String?) ?? 'Home Assistant',
    url: (map['url'] as String?) ?? '',
    version: (map['version'] as String?) ?? '',
  );
}

class AppStatus {
  const AppStatus({
    this.haConnected = false,
    this.haUrl = '',
    this.doorbells = const [],
    this.actions = const [],
    this.globalActionEntityIds = const [],
    this.notificationsGranted = true,
    this.microphoneGranted = false,
    this.fullScreenGranted = true,
    this.followMotion = false,
    this.pushReady = false,
    this.pushError,
    this.snapshotNotifications,
    this.ringtone,
  });

  final bool haConnected;
  final String haUrl;
  final List<DoorbellItem> doorbells;
  final List<ActionItem> actions;

  /// Actions shown on every doorbell's call screen.
  final List<String> globalActionEntityIds;
  final bool notificationsGranted;
  final bool microphoneGranted;
  final bool fullScreenGranted;
  final bool followMotion;
  final bool pushReady;
  final String? pushError;

  /// iOS only: whether ring snapshots may be shown as notifications
  /// (`granted`, `undecided` or `denied`). CallKit rings without them.
  final String? snapshotNotifications;

  /// Android only: name of the sound doorbell calls ring with.
  final String? ringtone;

  int get enabledCount => doorbells.where((d) => d.enabled).length;

  factory AppStatus.fromMap(Map<Object?, Object?> map) {
    final rawDoorbells = (map['doorbells'] as List<Object?>?) ?? const [];
    return AppStatus(
      haConnected: map['haConnected'] == true,
      haUrl: (map['haUrl'] as String?) ?? '',
      doorbells: rawDoorbells
          .whereType<Map<Object?, Object?>>()
          .map(DoorbellItem.fromMap)
          .toList(),
      actions: ((map['actions'] as List<Object?>?) ?? const [])
          .whereType<Map<Object?, Object?>>()
          .map(ActionItem.fromMap)
          .where((a) => a.entityId.isNotEmpty)
          .toList(),
      globalActionEntityIds: ((map['globalActionEntityIds'] as List<Object?>?) ?? const [])
          .whereType<String>()
          .toList(),
      notificationsGranted: map['notificationsGranted'] != false,
      microphoneGranted: map['microphoneGranted'] == true,
      fullScreenGranted: map['fullScreenGranted'] != false,
      followMotion: map['followMotion'] == true,
      pushReady: map['pushReady'] == true,
      pushError: map['pushError'] as String?,
      snapshotNotifications: map['snapshotNotifications'] as String?,
      ringtone: map['ringtone'] as String?,
    );
  }
}

class _Preview {
  ({ImageProvider image, DateTime fetchedAt})? snapshot;
  Future<void>? pending;
  bool refreshFailed = false;

  // Resolve the same provider the card will paint. Keep the last good frame
  // and its timestamp until the replacement is decoded and ready to display.
  Future<bool> update(Uint8List bytes) async {
    final image = ResizeImage(MemoryImage(bytes), width: 1024);
    final stream = image.resolve(ImageConfiguration.empty);
    final ready = Completer<bool>();
    final listener = ImageStreamListener(
      (info, _) {
        info.dispose();
        ready.complete(true);
      },
      onError: (_, _) => ready.complete(false),
    );
    stream.addListener(listener);
    try {
      if (!await ready.future) return false;
      snapshot = (image: image, fetchedAt: DateTime.now());
      return true;
    } finally {
      stream.removeListener(listener);
    }
  }
}

class DoorbellCompanionController extends ChangeNotifier {
  DoorbellCompanionController() {
    _channel.setMethodCallHandler(_handleNativeCall);
    refreshStatus();
  }

  static const _channel = MethodChannel('doorbell_companion');

  bool loaded = false;
  AppStatus status = const AppStatus();
  List<DiscoveredInstance> discovered = const [];
  String? oauthProgress;
  String? oauthError;
  bool refreshing = false;
  bool disconnecting = false;
  bool _discoveryActive = false;
  bool _disposed = false;
  final _previews = <String, _Preview>{};
  bool get loadingPreviews => _previews.values.any((p) => p.pending != null);

  /// Camera whose test ring is scheduled, if any.
  String? testPushCamera;
  int testSeconds = 0;

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _previews.clear();
    _channel.setMethodCallHandler(null);
    super.dispose();
  }

  void _applyStatus(Map<Object?, Object?> raw) {
    loaded = true;
    final previousUrl = status.haUrl;
    status = AppStatus.fromMap(raw);
    if (!status.haConnected || previousUrl != status.haUrl) _previews.clear();
    if (status.haConnected) {
      _discoveryActive = false;
      final enabled = {for (final db in status.doorbells) if (db.enabled) db.cameraEntityId};
      _previews.removeWhere((camera, _) => !enabled.contains(camera));
      // Status updates also arrive on permission and push changes. Only load new cameras.
      if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
        for (final camera in enabled.where((id) => !_previews.containsKey(id))) {
          _loadPreview(camera);
        }
      }
    } else if (!_discoveryActive) {
      startDiscovery();
    }
    notifyListeners();
  }

  Future<void> refreshPreviews() async {
    if (!status.haConnected || disconnecting) return;
    final requests = [
      for (final db in status.doorbells)
        if (db.enabled) _loadPreview(db.cameraEntityId),
    ];
    notifyListeners();
    await Future.wait(requests);
  }

  Future<void> _loadPreview(String camera) {
    final preview = _previews.putIfAbsent(camera, _Preview.new);
    return preview.pending ??= _fetchPreview(camera, preview);
  }

  Future<void> _fetchPreview(String camera, _Preview preview) async {
    var updated = false;
    try {
      final bytes = await _channel.invokeMethod<Uint8List>('getDoorbellPreview', {'camera': camera});
      if (bytes != null && bytes.isNotEmpty && _previews[camera] == preview) {
        updated = await preview.update(bytes);
      }
    } on PlatformException {
      // A missed snapshot must not affect live viewing or call registration.
    } finally {
      if (_previews[camera] == preview) {
        preview.pending = null;
        preview.refreshFailed = !updated;
        notifyListeners();
      }
    }
  }

  Future<dynamic> _handleNativeCall(MethodCall call) async {
    switch (call.method) {
      case 'onStatusChanged':
        final raw = call.arguments as Map<Object?, Object?>?;
        if (raw != null) _applyStatus(raw);
      case 'onDiscoveredInstances':
        final raw = call.arguments as List<Object?>?;
        if (raw != null) {
          discovered = raw
              .whereType<Map<Object?, Object?>>()
              .map(DiscoveredInstance.fromMap)
              .where((i) => i.url.isNotEmpty)
              .toList();
          notifyListeners();
        }
      case 'onOAuthProgress':
        oauthProgress = call.arguments as String?;
        oauthError = null;
        notifyListeners();
      case 'onOAuthComplete':
        oauthProgress = null;
        oauthError = null;
        final raw = call.arguments as Map<Object?, Object?>?;
        if (raw != null) {
          _applyStatus(raw);
        } else {
          notifyListeners();
        }
      case 'onOAuthCancelled':
        oauthProgress = null;
        _discoveryActive = false;
        startDiscovery();
        notifyListeners();
      case 'onOAuthError':
        oauthProgress = null;
        oauthError = (call.arguments as String?) ?? 'Connection failed';
        _discoveryActive = false;
        startDiscovery();
        notifyListeners();
    }
  }

  Future<void> refreshStatus() async {
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>('getStatus');
      if (raw != null) _applyStatus(raw);
    } catch (_) {
      if (!loaded) {
        loaded = true;
        notifyListeners();
      }
    }
  }

  Future<void> startDiscovery() async {
    _discoveryActive = true;
    try {
      await _channel.invokeMethod('startDiscovery');
    } catch (_) {
      _discoveryActive = false;
    }
  }

  Future<void> startOAuth(String url) async {
    url = url.trim();
    if (url.isEmpty) return;
    oauthError = null;
    oauthProgress = 'Signing in to Home Assistant…';
    notifyListeners();
    try {
      await _channel.invokeMethod('startOAuth', {'url': url});
    } on PlatformException catch (e) {
      oauthProgress = null;
      oauthError = e.message ?? 'Invalid URL';
      notifyListeners();
    }
  }

  Future<void> cancelOAuth() async {
    oauthProgress = null;
    notifyListeners();
    try {
      await _channel.invokeMethod('cancelOAuth');
    } catch (_) {}
  }

  Future<String?> setDoorbellEnabled(String cameraEntityId, bool enabled) async {
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>('setDoorbellEnabled', {
        'cameraEntityId': cameraEntityId,
        'enabled': enabled,
      });
      if (raw != null) _applyStatus(raw);
      return null;
    } on PlatformException catch (e) {
      return e.message ?? 'Could not update the doorbell';
    }
  }

  Future<String?> setActionIcon(String entityId, String? icon) async {
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>('setActionIcon', {
        'entityId': entityId,
        'icon': icon,
      });
      if (raw != null) _applyStatus(raw);
      return null;
    } on PlatformException catch (e) {
      return e.message ?? 'Could not change the icon';
    }
  }

  /// Sets the call-screen actions for one doorbell, or for all doorbells when [cameraEntityId] is null.
  Future<String?> setDoorbellActions(String? cameraEntityId, List<String> actionEntityIds) async {
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>('setDoorbellActions', {
        'cameraEntityId': cameraEntityId ?? '',
        'actionEntityIds': actionEntityIds,
      });
      if (raw != null) _applyStatus(raw);
      return null;
    } on PlatformException catch (e) {
      return e.message ?? 'Could not update the actions';
    }
  }

  Future<String?> setFollowMotion(bool enabled) async {
    try {
      final raw = await _channel.invokeMapMethod<Object?, Object?>('setFollowMotion', {'enabled': enabled});
      if (raw != null) _applyStatus(raw);
      return null;
    } on PlatformException catch (e) {
      return e.message ?? 'Could not update video settings';
    }
  }

  Future<String?> refreshDoorbells() async {
    refreshing = true;
    notifyListeners();
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>('refreshDoorbells');
      if (raw != null) _applyStatus(raw);
      return null;
    } on PlatformException catch (e) {
      return e.message ?? 'Could not refresh doorbells';
    } finally {
      refreshing = false;
      notifyListeners();
    }
  }

  Future<String?> disconnect({bool forceLocal = false}) async {
    disconnecting = true;
    notifyListeners();
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'disconnect',
        {'forceLocal': forceLocal},
      );
      discovered = const [];
      oauthError = null;
      _discoveryActive = false;
      if (raw != null) {
        _applyStatus(raw);
      } else {
        await startDiscovery();
      }
      return null;
    } on PlatformException catch (e) {
      return e.message ?? 'Could not disconnect';
    } finally {
      disconnecting = false;
      notifyListeners();
    }
  }

  Future<String?> testCall(String camera) async {
    try {
      await _channel.invokeMethod('testCall', {'camera': camera});
      return null;
    } on PlatformException catch (e) {
      return e.message ?? 'Could not open the camera';
    }
  }

  Future<String?> testRemotePush(String camera) async {
    if (testPushCamera != null) return null;
    testPushCamera = camera;
    // Both native platforms schedule the push after three seconds, even when locked.
    testSeconds = 3;
    final countdown = Timer.periodic(const Duration(seconds: 1), (timer) {
      testSeconds = (3 - timer.tick).clamp(0, 3);
      if (testSeconds == 0) timer.cancel();
      notifyListeners();
    });
    notifyListeners();
    try {
      await _channel.invokeMethod('testRemotePush', {'camera': camera});
      return null;
    } on PlatformException catch (e) {
      return e.message ?? 'Could not send the test ring';
    } finally {
      countdown.cancel();
      testPushCamera = null;
      notifyListeners();
    }
  }

  Future<void> openUrl(String url) async {
    if (url.isEmpty) return;
    try {
      await _channel.invokeMethod('openUrl', {'url': url});
    } catch (_) {}
  }

  Future<void> openRingtoneSettings() async {
    try {
      await _channel.invokeMethod('openRingtoneSettings');
    } catch (_) {}
  }

  Future<void> requestPermission(String type) async {
    try {
      await _channel.invokeMethod('requestPermissions', {'type': type});
    } catch (_) {}
  }
}

const _brandBlue = Color(0xFF2F6BFF);

/// Strips the scheme and trailing slash so URLs read as host names in the UI.
String _displayUrl(String url) =>
    url.replaceFirst(RegExp(r'^https?://'), '').replaceFirst(RegExp(r'/$'), '');

void _showMessage(BuildContext context, String message) {
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message), behavior: SnackBarBehavior.floating));
}

class DoorbellCompanionApp extends StatefulWidget {
  const DoorbellCompanionApp({super.key});

  @override
  State<DoorbellCompanionApp> createState() => _DoorbellCompanionAppState();
}

class _DoorbellCompanionAppState extends State<DoorbellCompanionApp> {
  late final DoorbellCompanionController controller = DoorbellCompanionController();

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  ThemeData _buildTheme(Brightness brightness) {
    final scheme = ColorScheme.fromSeed(
      seedColor: _brandBlue,
      brightness: brightness,
    );
    return ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      cardTheme: CardThemeData(
        elevation: 0,
        color: scheme.surfaceContainerLow,
        margin: EdgeInsets.zero,
      ),
      inputDecorationTheme: const InputDecorationTheme(border: OutlineInputBorder()),
    );
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: _appName,
    debugShowCheckedModeBanner: false,
    themeMode: ThemeMode.system,
    theme: _buildTheme(Brightness.light),
    darkTheme: _buildTheme(Brightness.dark),
    home: HomeScreen(controller: controller),
  );
}

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key, required this.controller});

  final DoorbellCompanionController controller;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  final _urlController = TextEditingController();
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onResume: widget.controller.refreshPreviews);
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _urlController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.controller,
    builder: (context, _) {
      if (!widget.controller.loaded) {
        return const Scaffold();
      }
      final st = widget.controller.status;
      return Scaffold(
        appBar: st.haConnected
            ? AppBar(
                title: const Text('Doorbells'),
                actions: [
                  if (st.enabledCount > 0)
                    IconButton(
                      icon: const Icon(Icons.refresh),
                      tooltip: 'Refresh previews',
                      onPressed: widget.controller.loadingPreviews ? null : widget.controller.refreshPreviews,
                    ),
                  IconButton(
                    icon: const Icon(Icons.settings_outlined),
                    tooltip: 'Settings',
                    onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => SettingsScreen(controller: widget.controller),
                      ),
                    ),
                  ),
                ],
              )
            : null,
        body: SafeArea(
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 250),
            child: st.haConnected
                ? _ConnectedBody(
                    key: const ValueKey('connected'),
                    controller: widget.controller,
                  )
                : _OnboardingBody(
                    key: const ValueKey('onboarding'),
                    controller: widget.controller,
                    urlController: _urlController,
                  ),
          ),
        ),
      );
    },
  );
}

class _AppLogo extends StatelessWidget {
  const _AppLogo({this.size = 88});

  final double size;

  @override
  Widget build(BuildContext context) =>
      Image.asset('assets/icon/app_logo.png', width: size, height: size);
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader(this.title);

  final String title;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 0, 4, 10),
      child: Text(
        title,
        style: theme.textTheme.titleSmall?.copyWith(
          color: theme.colorScheme.primary,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

class _DividedCard extends StatelessWidget {
  const _DividedCard({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Card(
    clipBehavior: Clip.antiAlias,
    child: Column(
      children: [
        for (int i = 0; i < children.length; i++) ...[
          if (i > 0) const Divider(height: 1, indent: 56),
          children[i],
        ],
      ],
    ),
  );
}

class _Banner extends StatelessWidget {
  const _Banner({
    required this.icon,
    required this.title,
    required this.message,
    this.error = false,
    this.onTap,
  });

  final IconData icon;
  final String title;
  final String message;
  final bool error;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final bg = error ? scheme.errorContainer : scheme.tertiaryContainer;
    final fg = error ? scheme.onErrorContainer : scheme.onTertiaryContainer;
    return Card(
      color: bg,
      clipBehavior: Clip.antiAlias,
      child: ListTile(
        leading: Icon(icon, color: fg),
        title: Text(title, style: TextStyle(color: fg, fontWeight: FontWeight.w600)),
        subtitle: Text(message, style: TextStyle(color: fg.withValues(alpha: 0.85))),
        trailing: onTap != null ? Icon(Icons.chevron_right, color: fg) : null,
        onTap: onTap,
      ),
    );
  }
}

class _OnboardingBody extends StatelessWidget {
  const _OnboardingBody({
    super.key,
    required this.controller,
    required this.urlController,
  });

  final DoorbellCompanionController controller;
  final TextEditingController urlController;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final progress = controller.oauthProgress;

    if (progress != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const _AppLogo(size: 72),
              const SizedBox(height: 32),
              const SizedBox(width: 160, child: LinearProgressIndicator()),
              const SizedBox(height: 20),
              Text(progress, style: theme.textTheme.titleMedium, textAlign: TextAlign.center),
              const SizedBox(height: 16),
              TextButton(
                onPressed: controller.cancelOAuth,
                child: const Text('Cancel'),
              ),
            ],
          ),
        ),
      );
    }

    return ListView(
      padding: const EdgeInsets.fromLTRB(20, 32, 20, 32),
      children: [
        const Center(child: _AppLogo()),
        const SizedBox(height: 24),
        Text(
          _appName,
          style: theme.textTheme.headlineMedium?.copyWith(fontWeight: FontWeight.w600),
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 8),
        Text(
          'Connect Home Assistant to get incoming calls with live video when someone rings.',
          style: theme.textTheme.bodyLarge?.copyWith(color: scheme.onSurfaceVariant),
          textAlign: TextAlign.center,
        ),
        if (controller.oauthError != null) ...[
          const SizedBox(height: 24),
          _Banner(
            icon: Icons.error_outline,
            title: 'Could not connect',
            message: controller.oauthError!,
            error: true,
          ),
        ],
        const SizedBox(height: 32),
        const _SectionHeader('On your network'),
        if (controller.discovered.isEmpty)
          Card(
            child: ListTile(
              leading: const SizedBox(
                width: 24,
                height: 24,
                child: CircularProgressIndicator(strokeWidth: 2.2),
              ),
              title: const Text('Looking for Home Assistant…'),
              subtitle: Text(
                'Not at home? Enter your URL below.',
                style: TextStyle(color: scheme.onSurfaceVariant),
              ),
            ),
          )
        else
          _DividedCard(
            children: [
              for (final inst in controller.discovered)
                ListTile(
                  leading: const Icon(Icons.home_outlined),
                  title: Text(inst.name),
                  subtitle: Text(
                    inst.version.isNotEmpty
                        ? '${_displayUrl(inst.url)} · ${inst.version}'
                        : _displayUrl(inst.url),
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => controller.startOAuth(inst.url),
                ),
            ],
          ),
        const SizedBox(height: 28),
        const _SectionHeader('Enter a URL'),
        TextField(
          controller: urlController,
          keyboardType: TextInputType.url,
          textInputAction: TextInputAction.go,
          autocorrect: false,
          enableSuggestions: false,
          decoration: const InputDecoration(
            hintText: 'https://ha.example.com',
            prefixIcon: Icon(Icons.link),
          ),
          onSubmitted: controller.startOAuth,
        ),
        const SizedBox(height: 12),
        ValueListenableBuilder<TextEditingValue>(
          valueListenable: urlController,
          builder: (context, value, _) => FilledButton.icon(
            onPressed: value.text.trim().isEmpty
                ? null
                : () => controller.startOAuth(value.text),
            icon: const Icon(Icons.login),
            label: const Text('Sign in'),
          ),
        ),
      ],
    );
  }
}

class _CallStatus extends StatelessWidget {
  const _CallStatus(this.status);

  final AppStatus status;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final ready = status.pushReady && status.notificationsGranted;
    final settingUp = !status.pushReady && status.pushError == null && status.notificationsGranted;
    final message = settingUp ? 'Setting up calls…' : 'Calls paused';
    final color = ready ? theme.colorScheme.primary : theme.colorScheme.onSurfaceVariant;
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 0, 4, 16),
      child: Row(
        children: [
          Icon(ready ? Icons.notifications_active_outlined : Icons.notifications_paused_outlined,
              size: 20, color: color),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              ready ? 'Ready for calls' : message,
              style: theme.textTheme.titleSmall?.copyWith(color: color),
            ),
          ),
        ],
      ),
    );
  }
}

class _ConnectedBody extends StatelessWidget {
  const _ConnectedBody({super.key, required this.controller});

  final DoorbellCompanionController controller;

  Future<void> _refresh(BuildContext context) async {
    final previews = controller.refreshPreviews();
    final err = await controller.refreshDoorbells();
    await previews;
    if (err != null && context.mounted) _showMessage(context, err);
  }

  @override
  Widget build(BuildContext context) {
    final st = controller.status;
    final enabled = st.doorbells.where((d) => d.enabled).toList();
    final canRing = st.pushReady && controller.testPushCamera == null;

    return RefreshIndicator(
      onRefresh: () => _refresh(context),
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
        children: [
          if (enabled.isNotEmpty) _CallStatus(st),
          if (!st.notificationsGranted) ...[
            _Banner(
              icon: Icons.notifications_off_outlined,
              title: 'Allow notifications',
              message: 'Needed to ring this phone when someone is at the door.',
              error: true,
              onTap: () => controller.requestPermission('notifications'),
            ),
            const SizedBox(height: 12),
          ],
          if (st.snapshotNotifications == 'undecided') ...[
            _Banner(
              icon: Icons.photo_camera_outlined,
              title: 'See who is at the door',
              message: 'Allow notifications to get a camera snapshot when the doorbell rings.',
              onTap: () => controller.requestPermission('notifications'),
            ),
            const SizedBox(height: 12),
          ],
          if (!st.fullScreenGranted) ...[
            _Banner(
              icon: Icons.screen_lock_portrait_outlined,
              title: 'Allow full-screen calls',
              message: 'Needed to show the call over your lock screen.',
              onTap: () => controller.requestPermission('fullScreen'),
            ),
            const SizedBox(height: 12),
          ],
          if (!st.pushReady) ...[
            _Banner(
              icon: Icons.phonelink_ring_outlined,
              title: st.pushError != null ? 'Call registration failed' : 'Registering for calls…',
              message: st.pushError ?? 'Waiting for push registration.',
              error: st.pushError != null,
              onTap: st.pushError != null ? () => _refresh(context) : null,
            ),
            const SizedBox(height: 12),
          ],
          if (enabled.isEmpty)
            Card(
              child: ListTile(
                leading: const Icon(Icons.doorbell_outlined),
                title: Text(st.doorbells.isEmpty ? 'No doorbells found' : 'No doorbells turned on'),
                subtitle: Text(
                  st.doorbells.isEmpty
                      ? 'Pull down to search Home Assistant again'
                      : 'Turn one on in Settings to test it here',
                ),
              ),
            )
          else ...[
            for (final db in enabled) ...[
              _DoorbellCard(
                doorbell: db,
                preview: controller._previews[db.cameraEntityId],
                countdown: controller.testPushCamera == db.cameraEntityId ? controller.testSeconds : null,
                canRing: canRing,
                onView: () async {
                  final err = await controller.testCall(db.cameraEntityId);
                  if (err != null && context.mounted) _showMessage(context, err);
                },
                onTestRing: () async {
                  final err = await controller.testRemotePush(db.cameraEntityId);
                  if (err != null && context.mounted) _showMessage(context, err);
                },
              ),
              const SizedBox(height: 16),
            ],
          ],
        ],
      ),
    );
  }
}

class _DoorbellCard extends StatelessWidget {
  const _DoorbellCard({
    required this.doorbell,
    required this.preview,
    required this.countdown,
    required this.canRing,
    required this.onView,
    required this.onTestRing,
  });

  final DoorbellItem doorbell;
  final _Preview? preview;
  final int? countdown;
  final bool canRing;
  final VoidCallback onView;
  final VoidCallback onTestRing;

  @override
  Widget build(BuildContext context) {
    final view = FilledButton.icon(
      onPressed: onView,
      icon: const Icon(Icons.videocam_outlined),
      label: const Text('View live'),
    );
    final ring = TextButton.icon(
      onPressed: canRing ? onTestRing : null,
      icon: const Icon(Icons.notifications_active_outlined),
      label: Text(switch (countdown) {
        null => 'Test ring',
        0 => 'Sending…',
        _ => 'Ring in ${countdown}s',
      }),
    );
    return Card(
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _CameraPreview(name: doorbell.name, preview: preview, onView: onView),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: LayoutBuilder(
              builder: (context, constraints) {
                final labelSize = Theme.of(context).textTheme.labelLarge!.fontSize!;
                final scale = MediaQuery.textScalerOf(context).scale(labelSize) / labelSize;
                if (constraints.maxWidth < 280 * scale) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [view, const SizedBox(height: 8), ring],
                  );
                }
                return Row(children: [Expanded(child: view), const SizedBox(width: 8), ring]);
              },
            ),
          ),
        ],
      ),
    );
  }
}

class _CameraPreview extends StatelessWidget {
  const _CameraPreview({required this.name, required this.preview, required this.onView});

  final String name;
  final _Preview? preview;
  final VoidCallback onView;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final snapshot = preview?.snapshot;
    final loading = preview == null || preview!.pending != null;

    Widget frame(String detail, [Widget? image]) => Stack(
      fit: StackFit.passthrough,
      children: [
        if (image != null) Positioned.fill(child: image),
        Container(
          alignment: Alignment.bottomLeft,
          padding: const EdgeInsets.all(16),
          decoration: image == null
              ? BoxDecoration(color: scheme.surfaceContainerHigh)
              : const BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [Colors.transparent, Colors.black54, Colors.black87],
                    stops: [0.25, 0.72, 1],
                  ),
                ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (image == null) ...[
                Icon(Icons.image_outlined, color: scheme.onSurfaceVariant),
                const SizedBox(height: 8),
              ],
              Text(
                name,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleLarge?.copyWith(color: image == null ? scheme.onSurface : Colors.white),
              ),
              const SizedBox(height: 2),
              Text(
                detail,
                style: theme.textTheme.bodySmall?.copyWith(color: image == null ? scheme.onSurfaceVariant : Colors.white),
              ),
            ],
          ),
        ),
        if (loading && snapshot == null)
          const Positioned(top: 0, left: 0, right: 0, child: LinearProgressIndicator()),
        Positioned.fill(
          child: Material(
            type: MaterialType.transparency,
            child: InkWell(onTap: onView, excludeFromSemantics: true),
          ),
        ),
      ],
    );

    return Semantics(
      button: true,
      onTap: onView,
      label: 'View live',
      child: LayoutBuilder(
        builder: (context, constraints) => ConstrainedBox(
          constraints: BoxConstraints(minHeight: (constraints.maxWidth * 9 / 16).clamp(0.0, 360.0)),
          child: snapshot == null
              ? frame(loading ? 'Loading preview…' : 'Preview unavailable')
              : Image(
                  key: ObjectKey(preview),
                  image: snapshot.image,
                  fit: BoxFit.cover,
                  gaplessPlayback: true,
                  excludeFromSemantics: true,
                  errorBuilder: (_, _, _) => frame('Preview unavailable'),
                  frameBuilder: (context, image, _, _) {
                    final time = TimeOfDay.fromDateTime(snapshot.fetchedAt).format(context);
                    final label = preview!.refreshFailed ? 'Refresh failed · Last updated' : 'Updated';
                    return frame('$label at $time', image);
                  },
                ),
        ),
      ),
    );
  }
}

class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key, required this.controller});

  final DoorbellCompanionController controller;

  static String _actionSummary(AppStatus st, List<String> ids) {
    final names = [
      for (final id in ids)
        st.actions.where((a) => a.entityId == id).map((a) => a.name).firstOrNull ?? id,
    ];
    return names.isEmpty ? 'No actions' : names.join(', ');
  }

  /// Returns the chosen icon key, an empty string for the default icon, or null if dismissed.
  Future<String?> _pickIcon(BuildContext context, String name, String? current) {
    return showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Icon for $name'),
        content: SizedBox(
          width: double.maxFinite,
          child: Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final entry in actionIcons.entries)
                IconButton.filledTonal(
                  tooltip: entry.key.replaceAll('_', ' '),
                  isSelected: entry.key == current,
                  icon: Icon(entry.value),
                  onPressed: () => Navigator.of(ctx).pop(entry.key),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(''), child: const Text('Default')),
          TextButton(onPressed: () => Navigator.of(ctx).pop(), child: const Text('Cancel')),
        ],
      ),
    );
  }

  Future<void> _pickActions(BuildContext context, DoorbellItem? db, String title) async {
    final actions = controller.status.actions;
    final selected = <String>{...(db?.actionEntityIds ?? controller.status.globalActionEntityIds)};
    var query = '';
    String? domain; // null shows every type
    var onlySelected = false;
    final icons = {for (final a in actions) a.entityId: a.icon};
    final domains = {for (final a in actions) a.domain}.toList()..sort();
    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setState) {
          final needle = query.trim().toLowerCase();
          final visible = [
            for (final a in actions)
              if ((domain == null || a.domain == domain) &&
                  (!onlySelected || selected.contains(a.entityId)) &&
                  (needle.isEmpty ||
                      a.name.toLowerCase().contains(needle) ||
                      a.entityId.toLowerCase().contains(needle)))
                a,
          ];
          return AlertDialog(
            title: Text('Actions for $title'),
            content: SizedBox(
              width: double.maxFinite,
              height: 420,
              child: actions.isEmpty
                  ? const Text('No lock, cover, light, switch, button or script entities found in Home Assistant. Pull down on the home screen to refresh.')
                  : Column(
                      children: [
                        TextField(
                          decoration: const InputDecoration(
                            prefixIcon: Icon(Icons.search),
                            hintText: 'Search name or entity ID',
                            isDense: true,
                          ),
                          onChanged: (value) => setState(() => query = value),
                        ),
                        const SizedBox(height: 8),
                        SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          child: Row(
                            children: [
                              FilterChip(
                                label: Text('Selected (${selected.length})'),
                                selected: onlySelected,
                                onSelected: (on) => setState(() => onlySelected = on),
                              ),
                              for (final d in domains) ...[
                                const SizedBox(width: 6),
                                ChoiceChip(
                                  label: Text(d),
                                  selected: domain == d,
                                  onSelected: (on) => setState(() => domain = on ? d : null),
                                ),
                              ],
                            ],
                          ),
                        ),
                        Expanded(
                          child: visible.isEmpty
                              ? const Center(child: Text('No matching entities'))
                              : ListView(
                                  children: [
                                    for (final action in visible)
                                      ListTile(
                                        onTap: () => setState(() {
                                          if (!selected.remove(action.entityId)) selected.add(action.entityId);
                                        }),
                                        // The icon button and the row toggle are separate tap targets.
                                        leading: IconButton(
                                          tooltip: 'Choose icon',
                                          icon: Icon(
                                            ActionItem(
                                              entityId: action.entityId,
                                              name: action.name,
                                              icon: icons[action.entityId],
                                            ).iconData,
                                          ),
                                          onPressed: () async {
                                            final picked = await _pickIcon(ctx, action.name, icons[action.entityId]);
                                            if (picked == null) return;
                                            final key = picked.isEmpty ? null : picked;
                                            setState(() => icons[action.entityId] = key);
                                            final err = await controller.setActionIcon(action.entityId, key);
                                            if (err != null && context.mounted) _showMessage(context, err);
                                          },
                                        ),
                                        title: Text(action.name),
                                        subtitle: Text(action.entityId),
                                        trailing: Checkbox(
                                          value: selected.contains(action.entityId),
                                          onChanged: (on) => setState(() {
                                            if (on == true) {
                                              selected.add(action.entityId);
                                            } else {
                                              selected.remove(action.entityId);
                                            }
                                          }),
                                        ),
                                      ),
                                  ],
                                ),
                        ),
                      ],
                    ),
            ),
            actions: [
              TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('Cancel')),
              TextButton(onPressed: () => Navigator.of(ctx).pop(true), child: const Text('Save')),
            ],
          );
        },
      ),
    );
    if (saved != true) return;
    // Keep the order of the entity list so buttons always appear in the same place.
    final ordered = [for (final a in actions) if (selected.contains(a.entityId)) a.entityId];
    final err = await controller.setDoorbellActions(db?.cameraEntityId, ordered);
    if (err != null && context.mounted) _showMessage(context, err);
  }

  Future<void> _confirmDisconnect(BuildContext context) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final scheme = Theme.of(ctx).colorScheme;
        return AlertDialog(
          icon: const Icon(Icons.logout),
          title: const Text('Disconnect Home Assistant?'),
          content: const Text(
            'This removes this phone’s doorbell subscriptions and Mobile App registration from Home Assistant and revokes its sign-in session. The shared automation stays active for other phones.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: scheme.error,
                foregroundColor: scheme.onError,
              ),
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('Disconnect'),
            ),
          ],
        );
      },
    );
    if (confirmed != true || !context.mounted) return;
    final err = await controller.disconnect();
    if (!context.mounted) return;
    if (err == null) {
      Navigator.of(context).pop();
      return;
    }
    final forceLocal = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final scheme = Theme.of(ctx).colorScheme;
        return AlertDialog(
          icon: const Icon(Icons.warning_amber_rounded),
          title: const Text('Could not clean up Home Assistant'),
          content: Text(
            '$err\n\nYou can still disconnect this phone locally. If Home Assistant is still running, remove this phone’s Mobile App integration there.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: scheme.error,
                foregroundColor: scheme.onError,
              ),
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('Disconnect this phone'),
            ),
          ],
        );
      },
    );
    if (forceLocal != true || !context.mounted) return;
    final localErr = await controller.disconnect(forceLocal: true);
    if (!context.mounted) return;
    if (localErr != null) {
      _showMessage(context, localErr);
    } else {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller,
    builder: (context, _) {
      final theme = Theme.of(context);
      final scheme = theme.colorScheme;
      final st = controller.status;
      final isAndroid = theme.platform == TargetPlatform.android;

      return PopScope(
        canPop: !controller.disconnecting,
        child: Scaffold(
          appBar: AppBar(
          title: const Text('Settings'),
          actions: [
            IconButton(
              icon: controller.refreshing
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2.2),
                    )
                  : const Icon(Icons.refresh),
              tooltip: 'Sync with Home Assistant',
              onPressed: controller.refreshing || controller.disconnecting
                  ? null
                  : () async {
                      final err = await controller.refreshDoorbells();
                      if (!context.mounted) return;
                      _showMessage(context, err ?? 'Doorbells synced with Home Assistant');
                    },
            ),
          ],
        ),
        body: SafeArea(
          top: false,
          child: ListView(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
            children: [
              const _SectionHeader('Doorbells'),
              if (st.doorbells.isEmpty)
                const Card(
                  child: ListTile(
                    leading: Icon(Icons.search_off),
                    title: Text('No doorbells found'),
                    subtitle: Text('Tap refresh to scan Home Assistant again'),
                  ),
                )
              else
                _DividedCard(
                  children: [
                    for (final db in st.doorbells)
                      SwitchListTile(
                        value: db.enabled,
                        onChanged: controller.disconnecting
                            ? null
                            : (val) async {
                                final err = await controller.setDoorbellEnabled(db.cameraEntityId, val);
                                if (err != null && context.mounted) _showMessage(context, err);
                              },
                        secondary: const Icon(Icons.doorbell_outlined),
                        title: Text(db.name),
                        subtitle: Text(
                          db.cameraEntityId.replaceFirst('camera.', ''),
                          style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                      ),
                  ],
                ),
              Padding(
                padding: const EdgeInsets.fromLTRB(4, 8, 4, 0),
                child: Text(
                  'Doorbells that are on ring this phone through a Home Assistant automation.',
                  style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                ),
              ),
              if (st.doorbells.isNotEmpty) ...[
                const SizedBox(height: 28),
                const _SectionHeader('Call actions'),
                _DividedCard(
                  children: [
                    ListTile(
                      leading: const Icon(Icons.touch_app_outlined),
                      title: const Text('All doorbells'),
                      subtitle: Text(
                        _actionSummary(st, st.globalActionEntityIds),
                        style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: controller.disconnecting ? null : () => _pickActions(context, null, 'All doorbells'),
                    ),
                    for (final db in st.doorbells)
                      ListTile(
                        leading: const Icon(Icons.doorbell_outlined),
                        title: Text(db.name),
                        subtitle: Text(
                          _actionSummary(st, db.actionEntityIds),
                          style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: controller.disconnecting ? null : () => _pickActions(context, db, db.name),
                      ),
                  ],
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(4, 8, 4, 0),
                  child: Text(
                    'Choose locks, covers, lights, switches, buttons and scripts to show as buttons on the call screen. Opening locks and covers asks you to unlock the phone first.',
                    style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                ),
              ],
              const SizedBox(height: 28),
              const _SectionHeader('Video'),
              _DividedCard(
                children: [
                  SwitchListTile(
                    secondary: const Icon(Icons.center_focus_strong),
                    title: const Text('Follow motion'),
                    subtitle: const Text('Keep nearby movement in view when video fills the screen.'),
                    value: st.followMotion,
                    onChanged: (enabled) async {
                      final err = await controller.setFollowMotion(enabled);
                      if (err != null && context.mounted) _showMessage(context, err);
                    },
                  ),
                ],
              ),
              if (st.ringtone != null) ...[
                const SizedBox(height: 28),
                const _SectionHeader('Ringing'),
                _DividedCard(
                  children: [
                    ListTile(
                      leading: const Icon(Icons.music_note_outlined),
                      title: const Text('Ringtone'),
                      subtitle: Text(st.ringtone!),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: controller.openRingtoneSettings,
                    ),
                  ],
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(4, 8, 4, 0),
                  child: Text(
                    'Opens Android settings. Change Sound to pick the ringtone, or choose Silent to only vibrate.',
                    style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                ),
              ],
              const SizedBox(height: 28),
              const _SectionHeader('Permissions'),
              _DividedCard(
                children: [
                  if (isAndroid) ...[
                    _PermissionTile(
                      icon: Icons.notifications_outlined,
                      title: 'Notifications',
                      granted: st.notificationsGranted,
                      onTap: () => controller.requestPermission('notifications'),
                    ),
                    _PermissionTile(
                      icon: Icons.screen_lock_portrait_outlined,
                      title: 'Full-screen lock screen calls',
                      granted: st.fullScreenGranted,
                      onTap: () => controller.requestPermission('fullScreen'),
                    ),
                  ],
                  if (st.snapshotNotifications != null)
                    _PermissionTile(
                      icon: Icons.photo_camera_outlined,
                      title: 'Snapshot notifications',
                      granted: st.snapshotNotifications == 'granted',
                      onTap: () => controller.requestPermission('notifications'),
                    ),
                  _PermissionTile(
                    icon: Icons.mic_none_outlined,
                    title: 'Microphone for talkback',
                    granted: st.microphoneGranted,
                    onTap: () => controller.requestPermission('microphone'),
                  ),
                ],
              ),
              const SizedBox(height: 28),
              const _SectionHeader('Home Assistant'),
              _DividedCard(
                children: [
                  ListTile(
                    leading: const Icon(Icons.home_outlined),
                    title: const Text('Connected to'),
                    subtitle: Text(_displayUrl(st.haUrl)),
                  ),
                  ListTile(
                    leading: const Icon(Icons.open_in_new),
                    title: const Text('Open Home Assistant'),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => controller.openUrl(st.haUrl),
                  ),
                  ListTile(
                    leading: controller.disconnecting
                        ? const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.logout),
                    title: Text(
                      controller.disconnecting ? 'Disconnecting…' : 'Disconnect',
                      style: TextStyle(color: scheme.error),
                    ),
                    onTap: controller.disconnecting ? null : () => _confirmDisconnect(context),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
      );
    },
  );
}

class _PermissionTile extends StatelessWidget {
  const _PermissionTile({
    required this.icon,
    required this.title,
    required this.granted,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final bool granted;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return ListTile(
      leading: Icon(icon),
      title: Text(title),
      subtitle: Text(granted ? 'Allowed' : 'Not allowed · tap to allow'),
      trailing: granted
          ? Icon(Icons.check_circle, color: scheme.primary)
          : Icon(Icons.error_outline, color: scheme.error),
      onTap: granted ? null : onTap,
    );
  }
}
