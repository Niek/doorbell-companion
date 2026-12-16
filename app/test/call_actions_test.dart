import 'package:doorbell_companion/main.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  test('status carries selectable actions and per-doorbell choices', () {
    final status = AppStatus.fromMap({
      'haConnected': true,
      'doorbells': [
        {
          'cameraEntityId': 'camera.front',
          'name': 'Front',
          'enabled': true,
          'actionEntityIds': ['lock.gate', 'light.porch'],
        },
        {'cameraEntityId': 'camera.back', 'name': 'Back'},
      ],
      'actions': [
        {'entityId': 'lock.gate', 'name': 'Gate', 'domain': 'lock', 'icon': 'key'},
        {'entityId': 'light.porch', 'name': 'Porch light', 'domain': 'light'},
        {'name': 'Broken'},
      ],
      'globalActionEntityIds': ['script.welcome'],
    });

    expect(status.actions.map((a) => a.entityId), ['lock.gate', 'light.porch']);
    expect(status.actions.first.domain, 'lock');
    expect(status.actions.first.icon, 'key');
    expect((status.actions.first.iconWidget(status.actions.first.icon) as Icon).icon, actionIcons['key']);
    expect((status.actions.last.iconWidget(null) as Icon).icon, actionIcons['light']);
    expect(status.doorbells.first.actionEntityIds, ['lock.gate', 'light.porch']);
    expect(status.doorbells.last.actionEntityIds, isEmpty);
    expect(status.globalActionEntityIds, ['script.welcome']);
  });
}
