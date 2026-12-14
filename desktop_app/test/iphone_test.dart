import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:phonebridge_desktop/backend.dart';
import 'package:phonebridge_desktop/iphone.dart';
import 'package:phonebridge_desktop/design.dart';

class _Controller extends DesktopController {
  @override
  bool get ready => true;
  final commands = <Map<String, dynamic>>[];
  @override
  Future<void> mutate(
    String route, [
    Map<String, dynamic> body = const {},
  ]) async {
    expect(route, 'iphone');
    commands.add(body);
  }
}

void main() {
  testWidgets(
    'iPhone requires explicit action consent, resets on target change and has a stop button',
    (tester) async {
      final controller = _Controller();
      addTearDown(controller.dispose);
      tester.view.physicalSize = const Size(430, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      Future<void> render(Map<String, dynamic> status) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: phoneTheme(),
            home: Scaffold(
              body: Padding(
                padding: const EdgeInsets.all(20),
                child: IPhonePanel(
                  controller: controller,
                  status: status,
                  t: (cn, en) => cn,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      Finder key(String name) => find.byKey(Key('iphone-$name'));
      await render({'state': 'idle'});
      await tester.tap(key('scan'));
      expect(controller.commands.single['action'], 'scan');
      final data = {
        'state': 'scanned',
        'phones': [
          {'id': 'id1', 'paired': true, 'label': 'iPhone', 'transport': 'wifi'},
        ],
        'relayRoomId': '1' * 64,
      };
      await render(data);
      expect(tester.widget<FilledButton>(key('start')).onPressed, isNull);
      await tester.enterText(key('team'), 'ABCDEFG012');
      await tester.enterText(key('bundle'), 'com.example.one');
      await tester.pumpAndSettle();
      await tester.tap(key('start'));
      expect(controller.commands.last['actions'], false);
      await tester.tap(key('actions'));
      await tester.pumpAndSettle();
      await tester.tap(key('start'));
      expect(controller.commands.last, {
        'action': 'start',
        'id': 'id1',
        'actions': true,
        'bundle': 'com.example.one',
        'team': 'ABCDEFG012',
        'viaRelay': false,
      });
      await tester.enterText(key('bundle'), 'com.example.other');
      await tester.pumpAndSettle();
      await tester.tap(key('start'));
      expect(controller.commands.last['actions'], false);
      await tester.tap(find.text('使用已配置的中继'));
      await tester.pumpAndSettle();
      await tester.tap(key('start'));
      expect(controller.commands.last['roomId'], '1' * 64);
      expect(controller.commands.last['cellular'], isNull);
      await tester.tap(key('actions'));
      await tester.pumpAndSettle();
      await tester.tap(key('cellular'));
      await tester.pumpAndSettle();
      await tester.tap(key('start'));
      expect(controller.commands.last['cellular'], true);
      expect(controller.commands.last['actions'], false);
      await render({
        ...data,
        'state': 'connected',
        'bundle': 'com.example.other',
        'deviceId': 'id1',
      });
      expect(key('start'), findsNothing);
      await tester.tap(key('stop'));
      expect(controller.commands.last, {'action': 'stop'});
      expect(tester.takeException(), isNull);
    },
  );
}
