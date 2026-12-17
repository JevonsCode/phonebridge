import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:phonebridge/automation_settings.dart';
import 'package:phonebridge/file_receive_setting.dart';
import 'package:phonebridge/operation_trails.dart';

void main() {
  const channel = MethodChannel('dev.phonebridge/control');
  testWidgets(
    'entering settings never mounts switches with provisional values',
    (tester) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      final calls = <String>[];
      for (var visit = 0; visit < 2; visit++) {
        final read = Completer<bool>();
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call.method);
          return read.future;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        await tester.pumpWidget(
          const MaterialApp(home: Scaffold(body: ListViewForTest())),
        );
        await tester.pump(const Duration(milliseconds: 80));
        expect(find.byType(Switch), findsNothing);
        read.complete(false);
        await tester.pump();
        await tester.pump();
        expect(
          tester.widgetList<Switch>(find.byType(Switch)).map((s) => s.value),
          [false, false, false],
        );
        expect(calls.every((m) => m.startsWith('get')), isTrue);
        await tester.pumpWidget(const SizedBox());
      }
    },
  );
}

class ListViewForTest extends StatelessWidget {
  const ListViewForTest({super.key});
  @override
  Widget build(BuildContext context) => const Column(
    children: [
      AutomationSetting(preference: 'Test', title: 'Test', subtitle: 'Test'),
      FileReceiveSetting(),
      OperationTrailSetting(),
    ],
  );
}
