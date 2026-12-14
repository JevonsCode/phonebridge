import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:phonebridge_desktop/app.dart';
import 'package:phonebridge_desktop/backend.dart';
import 'backend_test.dart' show statusData;

class _SettingsController extends DesktopController {
  @override
  bool get ready => true;
  final saved = <String>[];
  @override
  Future<void> mutate(
    String route, [
    Map<String, dynamic> body = const {},
  ]) async {
    expect(route, 'relay');
    saved.add(body['relayBaseUrl'] as String);
    setRelay(saved.last);
  }

  void setRelay(String value, {String state = 'waiting'}) {
    status = DesktopStatus({
      ...statusData(),
      'connected': false,
      'relay': {
        'baseUrl': value,
        'state': value.isEmpty ? 'off' : state,
        if (value.isNotEmpty) 'roomId': 'd' * 64,
      },
    });
    notifyListeners();
  }
}

void main() {
  testWidgets('edit relay prefix in Settings, show room ID and return to LAN', (
    tester,
  ) async {
    final controller = _SettingsController()..setRelay('');
    addTearDown(controller.dispose);
    tester.view.physicalSize = const Size(960, 1100);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(PhoneBridgeApp(controller: controller));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Settings').first);
    await tester.pumpAndSettle();
    final field = find.byKey(const Key('relay-url'));
    expect(field, findsOneWidget);
    await tester.enterText(field, 'ws://relay.example/phonebridge');
    await tester.tap(find.byKey(const Key('relay-save')));
    await tester.pumpAndSettle();
    expect(controller.saved, isEmpty);
    const url = 'wss://例子.example/phonebridge';
    await tester.enterText(field, url);
    await tester.tap(find.byKey(const Key('relay-save')));
    await tester.pumpAndSettle();
    expect(controller.saved, [url]);
    expect(find.text('Waiting for phone'), findsOneWidget);
    expect(find.byKey(const Key('relay-copy-room')), findsOneWidget);
    for (final error in {
      'route': 'Relay path not found (404)',
      'redirect': 'Redirect blocked. Use the final WSS address.',
      'certificate': 'Certificate not trusted. Check the hostname and chain.',
    }.entries) {
      controller.setRelay(url, state: error.key);
      await tester.pumpAndSettle();
      expect(find.text(error.value), findsOneWidget);
    }
    await tester.ensureVisible(find.byKey(const Key('relay-off')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('relay-off')));
    await tester.pumpAndSettle();
    expect(controller.saved, [url, '']);
    expect(tester.takeException(), isNull);
  });
}
