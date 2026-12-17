import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:phonebridge_desktop/backend.dart';
import 'package:phonebridge_desktop/relay_settings.dart';
import 'package:phonebridge_desktop/design.dart';
import 'backend_test.dart' show statusData;

class CloudController extends DesktopController {
  final calls = <String>[];
  bool runtimeMissing = false;
  bool multiple = false;
  bool denied = false;
  bool created = false;
  @override
  bool get ready => true;
  void show(String? role) {
    status = DesktopStatus({
      ...statusData(),
      'relay': {
        'baseUrl': role == null ? '' : 'wss://relay.example/phonebridge',
        'state': role == null ? 'off' : 'waiting',
        if (role != null) ...{
          if (role != 'manual') 'cloudRole': role,
          'roomId': 'a' * 64,
          'rooms': [
            {'roomId': 'a' * 64, 'state': 'waiting'},
          ],
        },
      },
    });
    changed();
  }

  @override
  Future<Map<String, dynamic>> relayCloud(
    String action, [
    Map<String, String> inputs = const {},
  ]) async {
    calls.add(action);
    switch (action) {
      case 'login':
        if (runtimeMissing) {
          throw const BackendFailure('request', 'cloud-runtime');
        }
        return {
          'accounts': [
            {'id': 'one', 'name': 'First account'},
            if (multiple) {'id': 'two', 'name': 'Second account'},
          ],
        };
      case 'deploy':
        expect(inputs['account'], multiple ? 'two' : 'one');
        show('owner');
      case 'join':
        if (denied) throw const BackendFailure('request', 'invite-invalid');
        expect(inputs['code'], 'demo-code');
        show('guest');
      case 'invite':
        created = true;
        return {'code': 'PB1.test-code', 'id': 'a' * 64};
      case 'list':
        return {
          'invites': [
            if (created) {'id': 'a' * 64, 'online': false, 'used': false},
          ],
        };
      case 'revoke':
        expect(inputs['id'], 'a' * 64);
        created = false;
    }
    return {};
  }
}

Widget surface(CloudController c, {bool zh = false}) => MaterialApp(
  theme: phoneTheme(),
  home: Scaffold(
    body: SingleChildScrollView(
      padding: const EdgeInsets.all(24),
      child: ListenableBuilder(
        listenable: c,
        builder: (context, _) => RelaySettings(
          controller: c,
          status: c.status!,
          presetUrl: '',
          t: (cn, en) => zh ? cn : en,
        ),
      ),
    ),
  ),
);
void main() {
  Future<CloudController> pump(WidgetTester tester) async {
    final c = CloudController()..show(null);
    addTearDown(c.dispose);
    await tester.pumpWidget(surface(c));
    await tester.pumpAndSettle();
    expect(c.calls, isEmpty);
    return c;
  }

  testWidgets('broken CLI does not ask the user to repeat OAuth', (
    tester,
  ) async {
    final c = await pump(tester);
    c.runtimeMissing = true;
    await tester.tap(find.byKey(const Key('cloud-deploy')));
    await tester.pumpAndSettle();
    expect(find.textContaining('bundled Cloudflare tool'), findsOneWidget);
    expect(find.textContaining('Authorize in your browser'), findsNothing);
    expect(c.calls, ['login']);
  });

  testWidgets(
    'single account deploys after consent and owner can issue and revoke',
    (tester) async {
      final c = await pump(tester);
      for (final name in ['cloud-deploy', 'cloud-invites', 'cloud-new-code']) {
        await tester.tap(find.byKey(Key(name)));
        await tester.pumpAndSettle();
      }
      expect(find.text('PB1.test-code'), findsOneWidget);
      await tester.tap(find.text('Revoke'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Revoke').last);
      await tester.pumpAndSettle();
      expect(c.calls, [
        'login',
        'deploy',
        'list',
        'invite',
        'list',
        'revoke',
        'list',
      ]);
      expect(find.text('PB1.test-code'), findsNothing);
    },
  );
  testWidgets(
    'manual relay manages invites without redeploying or switching rooms',
    (tester) async {
      final c = await pump(tester);
      c.show('manual');
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('cloud-deploy')), findsNothing);
      expect(c.calls, isEmpty);
      await tester.tap(find.byKey(const Key('cloud-invites')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('cloud-new-code')));
      await tester.pumpAndSettle();
      expect(c.calls, ['list', 'invite', 'list']);
      expect(c.status!.cloudRole, isNull);
      expect(c.status!.relayRoomId, 'a' * 64);
      expect(find.text('PB1.test-code'), findsOneWidget);
    },
  );
  testWidgets('custom invite shows the destination before redemption', (
    tester,
  ) async {
    final c = await pump(tester);
    await tester.tap(find.byKey(const Key('cloud-join')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('cloud-code')),
      'PB2.relay.example.${'a' * 43}',
    );
    await tester.tap(find.byKey(const Key('cloud-join-confirm')));
    await tester.pumpAndSettle();
    expect(find.textContaining('trust this host.'), findsOneWidget);
    expect(c.calls, isEmpty);
    await tester.tap(find.text('Trust and join'));
    await tester.pumpAndSettle();
    expect(c.calls, ['join']);
  });
  testWidgets('multiple accounts require selection', (tester) async {
    final c = await pump(tester);
    c.multiple = true;
    await tester.tap(find.byKey(const Key('cloud-deploy')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(c.calls, ['login']);
    await tester.tap(find.text('Second account'));
    await tester.pumpAndSettle();
    expect(c.calls, ['login', 'deploy']);
    expect(find.byKey(const Key('cloud-invites')), findsOneWidget);
  });
  testWidgets(
    'invite errors keep existing settings; guests cannot invite others or add rooms',
    (tester) async {
      final c = await pump(tester);
      for (final denied in [true, false]) {
        c.denied = denied;
        await tester.tap(find.byKey(const Key('cloud-join')));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const Key('cloud-code')),
          ' demo-code ',
        );
        await tester.tap(find.byKey(const Key('cloud-join-confirm')));
        await tester.pumpAndSettle();
        if (denied) expect(find.textContaining('already used'), findsOneWidget);
      }
      expect(c.status!.cloudRole, 'guest');
      expect(find.byKey(const Key('cloud-invites')), findsNothing);
      expect(find.byKey(const Key('relay-room-add')), findsNothing);
      expect(find.byKey(const Key('relay-pause')), findsOneWidget);
    },
  );
}
