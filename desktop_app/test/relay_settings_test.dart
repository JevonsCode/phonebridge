import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:phonebridge_desktop/app.dart';
import 'package:phonebridge_desktop/backend.dart';
import 'package:phonebridge_desktop/relay_settings.dart';
import 'backend_test.dart' show statusData;

class _SettingsController extends DesktopController {
  @override
  bool get ready => true;
  final saved = <String>[];
  final actions = <String>[];
  @override
  Future<void> mutate(
    String route, [
    Map<String, dynamic> body = const {},
  ]) async {
    expect(route, 'relay');
    if (body['action'] case final String action) {
      actions.add(action);
      if (action == 'delete') {
        expect(body['roomId'], status!.relayRoomId);
        setRelay('');
      } else {
        setRelay(
          status!.relayUrl!,
          state: action == 'pause' ? 'paused' : 'waiting',
        );
      }
      return;
    }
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
  roomTests();
  testWidgets('a preset only fills the field and never overrides saved rooms', (
    tester,
  ) async {
    final c = _SettingsController()..setRelay('');
    addTearDown(c.dispose);
    const base = 'wss://shared.example/phonebridge';
    const own = 'wss://own.example/phonebridge';
    Future<void> show(String preset) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RelaySettings(
              controller: c,
              status: c.status!,
              t: (_, en) => en,
              presetUrl: preset,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    final field = find.byKey(const Key('relay-url'));
    String value() => tester.widget<TextField>(field).controller!.text;
    await show('');
    expect(value(), isEmpty);
    await show('ws://shared.example/phonebridge');
    expect(value(), isEmpty);
    await show('wss://shared.example/phonebridge?key=invalid');
    expect(value(), isEmpty);
    await show(base);
    expect(value(), base);
    expect(c.saved, isEmpty);
    await tester.enterText(field, own);
    await show(base);
    expect(value(), own);
    await tester.tap(find.byKey(const Key('relay-save')));
    await show(base);
    expect(c.saved, [own]);
    expect(value(), own);
    await tester.tap(find.byKey(const Key('relay-pause')));
    await show(base);
    expect(c.saved, [own]);
    expect(find.text('Paused'), findsOneWidget);
    expect(find.text(own), findsOneWidget);
    expect(find.byKey(const Key('cloud-join')), findsNothing);
    expect(c.status!.relayActive, isFalse);
    await tester.tap(find.byKey(const Key('relay-resume')));
    await show(base);
    expect(value(), own);
    expect(c.status!.relayActive, isTrue);
    for (final confirm in [false, true]) {
      await tester.tap(find.byKey(const Key('relay-delete')));
      await tester.pumpAndSettle();
      expect(c.actions, ['pause', 'resume']);
      await tester.tap(find.text(confirm ? 'Confirm deletion' : 'Cancel'));
      await show(base);
    }
    expect(c.actions, ['pause', 'resume', 'delete']);
    expect(value(), base);
    await tester.tap(find.byKey(const Key('relay-save')));
    await show(base);
    expect(c.saved, [own, base]);
    expect(tester.takeException(), isNull);
  });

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
    await tester.ensureVisible(find.byKey(const Key('relay-pause')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('relay-pause')));
    await tester.pumpAndSettle();
    expect(controller.saved, [url]);
    expect(controller.actions, ['pause']);
    expect(find.byKey(const Key('relay-resume')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

class _RoomController extends DesktopController {
  @override
  bool get ready => true;
  final actions = <Map<String, dynamic>>[];
  @override
  Future<void> mutate(
    String route, [
    Map<String, dynamic> body = const {},
  ]) async {
    expect(route, 'relay');
    actions.add(body);
  }
}

void roomTests() {
  testWidgets(
    'change the pairing QR or add a room without changing the selected phone',
    (tester) async {
      tester.view.physicalSize = const Size(440, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final first = 'a' * 64, second = 'b' * 64;
      final c = _RoomController()
        ..status = DesktopStatus({
          ...statusData(),
          'qr': 'data:image/png;base64,AA==',
          'relay': {
            'baseUrl': 'wss://relay.example/phonebridge',
            'roomId': first,
            'state': 'connected',
            'pairingRoomId': second,
            'rooms': [
              {'roomId': first, 'state': 'connected', 'name': 'Phone A'},
              {'roomId': second, 'state': 'waiting', 'name': 'Phone B'},
            ],
          },
        });
      addTearDown(c.dispose);
      await tester.pumpWidget(PhoneBridgeApp(controller: c));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('show-pairing-qr')));
      await tester.pumpAndSettle();
      expect(find.text('Waiting for phone'), findsOneWidget);
      await tester.tap(find.byKey(ValueKey('relay-picker-$second')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Phone A').last);
      await tester.pumpAndSettle();
      expect(c.actions.single, {'action': 'pair', 'roomId': first});
      await tester.tap(find.byKey(const Key('relay-room-add')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('relay-room-name')),
        'Phone B',
      );
      await tester.tap(find.byKey(const Key('relay-room-create')));
      await tester.pumpAndSettle();
      expect(c.actions.length, 1);
      await tester.enterText(
        find.byKey(const Key('relay-room-name')),
        'Phone C',
      );
      await tester.tap(find.byKey(const Key('relay-room-create')));
      await tester.pumpAndSettle();
      expect(c.actions.last, {'action': 'add', 'name': 'Phone C'});
      await tester.pumpWidget(const SizedBox());
    },
  );
}
