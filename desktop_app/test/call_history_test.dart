import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:phonebridge_desktop/app.dart';
import 'package:phonebridge_desktop/backend.dart';
import 'backend_test.dart' show statusData;

typedef Request = Map<String, dynamic>;

class HistoryController extends DesktopController {
  HistoryController(this.respond) {
    status = DesktopStatus({
      ...statusData(),
      'devices': [
        {
          'id': 'phone-a',
          'name': 'Pixel 8',
          'connected': true,
          'busy': false,
          'readOnly': true,
        },
      ],
    });
  }
  final Future<OperationHistoryPage> Function(Request) respond;
  final List<Request> queries = [];
  @override
  Future<OperationHistoryPage> readOperationHistory(Request query) {
    queries.add(query);
    return respond(query);
  }
}

// Synthetic journal entries for navigation, rendering and API contract tests.
const call = {
  'time': '2026-10-11T08:04:18Z',
  'startedAt': '2026-10-11T08:04:17Z',
  'method': 'commit_text',
  'status': 'completed',
  'durationMs': 1200,
  'outcome': 'device_reported_success',
  'requestId': 'request-42',
  'deviceId': 'phone-a',
  'connectionId': 'connection-2',
  'controlId': 'control-5',
  'auditParams': {
    'packageName': 'dev.example.notes',
    'textLength': 15,
    'text': 'unlisted input',
  },
};
const legacy = {
  'time': '2026-10-11T08:02:17Z',
  'method': 'state',
  'status': 'started',
};
const released = {
  'time': '2026-10-11T08:05:32Z',
  'method': 'release_control',
  'controlEvent': 'released',
  'deviceId': 'phone-a',
  'status': 'completed',
  'controlDurationMs': 75000,
  'controlId': 'control-5',
};
const failed = {
  'time': '2026-10-11T08:03:55Z',
  'method': 'tap',
  'status': 'failed',
  'durationMs': 4,
  'deviceId': 'phone-a',
  'errorCode': 'READ_ONLY',
};
OperationHistoryPage result(
  List<Map<String, dynamic>> rows, {
  int? total,
  int page = 1,
  int? duration,
  int? control,
}) => OperationHistoryPage({
  'operations': rows,
  'page': page,
  'pageSize': 25,
  'total': total ?? rows.length,
  'totalDurationMs': duration,
  'controlDurationMs': control,
});

void size(WidgetTester tester, double width) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = Size(width, 800);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Future<void> open(
  WidgetTester tester,
  HistoryController c, {
  bool zh = false,
  GlobalKey? capture,
}) async {
  addTearDown(c.dispose);
  await tester.pumpWidget(
    RepaintBoundary(
      key: capture,
      child: PhoneBridgeApp(controller: c, initialChinese: zh),
    ),
  );
  expect(c.queries, isEmpty);
  await tester.tap(find.byIcon(Icons.history_rounded));
  await tester.pump();
}

Future<void> screenshot(
  WidgetTester tester,
  GlobalKey boundary,
  String name,
) async {
  final dir = Platform.environment['PHONEBRIDGE_HISTORY_SCREENSHOTS'];
  if (dir == null) return;
  await tester.runAsync(() async {
    final image =
        await (boundary.currentContext!.findRenderObject()
                as RenderRepaintBoundary)
            .toImage();
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    final file = File('$dir/$name.png');
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes!.buffer.asUint8List());
    image.dispose();
  });
}

void main() {
  for (final width in [1120.0, 440.0]) {
    for (final zh in [true, false]) {
      testWidgets('audit navigation, details and legacy rows $width zh=$zh', (
        tester,
      ) async {
        size(tester, width);
        final font = FontLoader('NotoSansSC')
          ..addFont(rootBundle.load('assets/fonts/NotoSansSC.ttf'));
        final icons = FontLoader('MaterialIcons')
          ..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'));
        await font.load();
        await icons.load();
        final rows = [released, call, failed, legacy];
        final c = HistoryController(
          (q) async => result(rows, duration: 1204, control: 75000),
        );
        final boundary = GlobalKey();
        await open(tester, c, zh: zh, capture: boundary);
        await tester.pumpAndSettle();
        expect(c.queries.single, {'page': 1, 'pageSize': 25});
        expect(find.text(zh ? '已知控制时长' : 'Known control time'), findsOneWidget);
        expect(find.text('1 min 15 s'), findsOneWidget);
        expect(find.textContaining('Pixel 8'), findsWidgets);
        await screenshot(
          tester,
          boundary,
          'call-history-${width.toInt()}-${zh ? "zh" : "en"}',
        );
        await tester.tap(find.text(zh ? '输入文本' : 'Enter text'));
        await tester.pumpAndSettle();
        for (final value in [
          'commit_text',
          'request-42',
          'phone-a',
          'connection-2',
          'control-5',
          'dev.example.notes',
          '15',
          '1200 ms',
        ]) {
          expect(find.text(value), findsOneWidget);
        }
        expect(find.text('unlisted input'), findsNothing);
        expect(
          find.text(zh ? '已知控制时长' : 'Known control time').hitTestable(),
          findsNothing,
        );
        await tester.tap(find.byTooltip(zh ? '关闭' : 'Close'));
        await tester.pumpAndSettle();
        await tester.tap(find.text(zh ? '已释放控制' : 'Control released'));
        await tester.pumpAndSettle();
        expect(find.text('75000 ms'), findsOneWidget);
        await tester.tap(find.byTooltip(zh ? '关闭' : 'Close'));
        await tester.pumpAndSettle();
        await tester.tap(find.text(zh ? '读取界面' : 'Read screen'));
        await tester.pumpAndSettle();
        final dialog = find.byType(AlertDialog);
        expect(
          find.descendant(of: dialog, matching: find.text('—')),
          findsOneWidget,
        );
        expect(find.text(zh ? '控制会话 ID' : 'Control session ID'), findsNothing);
        await tester.tap(find.byTooltip(zh ? '关闭' : 'Close'));
        await tester.pumpAndSettle();
        await tester.tap(find.text(zh ? '设置' : 'Settings').first);
        await tester.pumpAndSettle();
        expect(find.byType(ExpansionTile), findsNothing);
        expect(find.text(zh ? '检查更新' : 'Check for updates'), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }
  }

  testWidgets(
    'pages use filtered totals, filter dates are inclusive and settings preserves the query',
    (tester) async {
      size(tester, 1120);
      final c = HistoryController(
        (q) async => q['status'] == 'failed'
            ? result([failed], total: 2, duration: 4)
            : result(
                q['page'] == 1 ? [call] : [legacy],
                total: 26,
                page: q['page'],
                duration: 1204,
              ),
      );
      await open(tester, c);
      await tester.pumpAndSettle();
      expect(find.text('Page 1 of 2'), findsOneWidget);
      await tester.tap(find.byTooltip('Next page'));
      await tester.pumpAndSettle();
      expect(find.text('Page 2 of 2'), findsOneWidget);
      expect(c.queries.last['page'], 2);
      await tester.tap(find.byTooltip('Previous page'));
      await tester.pumpAndSettle();
      expect(c.queries.last['page'], 1);
      await tester.tap(find.text('Filters'));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(DropdownButtonFormField<String>).first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Failed').last);
      await tester.pumpAndSettle();
      await tester.tap(find.byType(DropdownButtonFormField<String>).last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Tap').last);
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Choose a device'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Pixel 8 · phone-a'));
      await tester.pumpAndSettle();
      final dates = find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextFormField),
      );
      await tester.enterText(dates.at(1), '2026-10-11');
      await tester.enterText(dates.at(2), '2026-02-31');
      await tester.tap(find.text('Apply filters'));
      await tester.pump();
      expect(find.text('Invalid date'), findsOneWidget);
      await tester.enterText(dates.at(2), '2026-10-10');
      await tester.tap(find.text('Apply filters'));
      await tester.pump();
      expect(find.text('Before start date'), findsOneWidget);
      await tester.enterText(dates.at(2), '2026-10-12');
      await tester.tap(find.text('Apply filters'));
      await tester.pumpAndSettle();
      final filtered = {
        'page': 1,
        'pageSize': 25,
        'status': 'failed',
        'method': 'tap',
        'deviceId': 'phone-a',
        'from': DateTime(2026, 10, 11).toUtc().toIso8601String(),
        'to': DateTime(2026, 10, 12, 23, 59, 59, 999).toUtc().toIso8601String(),
      };
      expect(c.queries.last, filtered);
      expect(find.text('Page 1 of 1'), findsOneWidget);
      expect(find.text('2'), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'READ_ONLY');
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();
      expect(c.queries.last, {...filtered, 'query': 'READ_ONLY'});
      await tester.tap(find.text('Settings').first);
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.history_rounded));
      await tester.pumpAndSettle();
      expect(c.queries.last, {...filtered, 'query': 'READ_ONLY'});
      expect(find.text('READ_ONLY'), findsOneWidget);
      await tester.tap(find.text('Clear filters'));
      await tester.pumpAndSettle();
      expect(c.queries.last, {'page': 1, 'pageSize': 25, 'query': 'READ_ONLY'});
      await tester.tap(find.byTooltip('Clear search'));
      await tester.pumpAndSettle();
      expect(c.queries.last, {'page': 1, 'pageSize': 25});
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'delayed pages cannot replace a new search, empty results differ from errors and retry works',
    (tester) async {
      final old = Completer<OperationHistoryPage>();
      var attempts = 0;
      final c = HistoryController((q) async {
        if (q['page'] == 2) return old.future;
        if (q['query'] == 'older') return result([]);
        if (q['query'] == 'offline' && ++attempts == 1) {
          throw const BackendFailure('unavailable');
        }
        return q.containsKey('query')
            ? result([failed])
            : result([call], total: 26);
      });
      await open(tester, c);
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Next page'));
      await tester.pump();
      await tester.enterText(find.byType(TextField), 'older');
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump();
      expect(find.text('No matching records.'), findsOneWidget);
      old.complete(result([legacy], page: 2, total: 26));
      await tester.pumpAndSettle();
      expect(find.text('Read screen'), findsNothing);
      expect(find.text('No matching records.'), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'offline');
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump();
      expect(
        find.textContaining('Could not read call history'),
        findsOneWidget,
      );
      await tester.tap(find.byTooltip('Refresh'));
      await tester.pumpAndSettle();
      expect(find.text('Failed'), findsOneWidget);
    },
  );
}
