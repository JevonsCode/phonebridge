import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:phonebridge_desktop/app.dart';
import 'package:phonebridge_desktop/backend.dart';
import 'package:phonebridge_desktop/desktop_activity.dart';
import 'package:phonebridge_desktop/desktop_update.dart';
import 'backend_test.dart' show statusData;

const sample = [1, 2, 3];
Map<String, dynamic> asset(String version, String suffix) {
  final name = 'phonebridge-$version-$suffix';
  return {
    'name': name,
    'state': 'uploaded',
    'size': sample.length,
    'digest': 'sha256:${sha256.convert(sample)}',
    'browser_download_url':
        'https://github.com/JevonsCode/phonebridge/releases/download/v$version/$name',
  };
}

Map<String, dynamic> release(String version, List<dynamic> assets) => {
  'tag_name': 'v$version',
  'draft': false,
  'prerelease': false,
  'assets': assets,
};
const suffix = 'macos-arm64.dmg';
final fixture = newestInstaller([
  release('1.10.0', [asset('1.10.0', suffix)]),
], suffix)!;

class HistoryController extends DesktopController {
  HistoryController() : super(installedVersion: '1.0.0');
  int reads = 0;
  @override
  Future<List<Map<String, dynamic>>> readOperations() async {
    reads++;
    if (reads == 1) throw const BackendFailure('unavailable');
    if (reads == 2) return [];
    return [
      {
        'time': '2026-01-01T12:00:00Z',
        'method': 'tap',
        'status': 'failed',
        'durationMs': 42,
        'errorCode': 'READ_ONLY',
        'deviceId': 'phone-a',
      },
    ];
  }
}

void main() {
  test('desktop releases have their own tag and asset URL', () {
    final installer = asset('0.9.2', suffix);
    installer['browser_download_url'] =
        (installer['browser_download_url'] as String).replaceFirst(
          '/download/v',
          '/download/desktop-v',
        );
    final selected = newestInstaller([
      release('0.9.3', [asset('0.9.3', 'arm64.apk')]),
      {
        ...release('0.9.2', [installer]),
        'tag_name': 'desktop-v0.9.2',
      },
      release('0.9.1', [asset('0.9.1', suffix)]),
    ], suffix);
    expect(selected!.url.toString(), installer['browser_download_url']);
  });

  test(
    'selects the latest matching stable installer for each packaged architecture',
    () {
      for (final entry in {
        Abi.macosArm64: suffix,
        Abi.macosX64: 'macos-x64.dmg',
        Abi.windowsX64: 'windows-setup.exe',
      }.entries) {
        expect(installerSuffix(entry.key), entry.value);
        final target = entry.value;
        final found = newestInstaller([
          release('3.0.0', [asset('3.0.0', 'arm64.apk')]),
          {
            ...release('4.0.0', [asset('4.0.0', target)]),
            'prerelease': true,
          },
          {
            ...release('5.0.0', [asset('5.0.0', target)]),
            'draft': true,
          },
          release('1.9.9', [asset('1.9.9', target)]),
          release('1.10.0', [asset('1.10.0', target)]),
        ], target);
        expect(found!.version.toString(), '1.10.0');
        expect(found.name, endsWith(target));
      }
      expect(
        () => newestInstaller([
          release('2.0.0', [
            {
              ...asset('2.0.0', suffix),
              'browser_download_url': 'https://example.org/file',
            },
          ]),
        ], suffix),
        throwsFormatException,
      );
    },
  );

  test('checks both length and digest before the installer can open', () async {
    final dir = await Directory.systemTemp.createTemp('update-test-');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/installer');
    for (final invalid in [
      [1],
      [1, 2, 4],
      [1, 2, 3, 4],
    ]) {
      await expectLater(
        writeVerifiedInstaller(fixture, file, Stream.value(invalid), (_) {}),
        throwsFormatException,
      );
    }
    final progress = <double>[];
    await writeVerifiedInstaller(
      fixture,
      file,
      Stream.fromIterable([
        [1],
        [2, 3],
      ]),
      progress.add,
    );
    expect(await file.readAsBytes(), sample);
    expect(progress.last, 1);
  });

  testWidgets(
    'update button checks, asks before download, retries, and opens installer',
    (tester) async {
      final check = Completer<DesktopRelease?>();
      var attempts = 0;
      final controller = UpdateController(
        check: (_) => check.future,
        install: (_, progress) async {
          progress(0.5);
          if (++attempts == 1) throw const FileSystemException();
        },
      );
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DesktopUpdateButton(
              controller: controller,
              version: '1.0.0',
              t: (cn, en) => en,
            ),
          ),
        ),
      );
      await tester.tap(find.text('Check for updates'));
      await tester.pump();
      expect(find.text('Checking…'), findsOneWidget);
      check.complete(fixture);
      await tester.pumpAndSettle();
      expect(attempts, 0);
      await tester.tap(find.text('Download and install 1.10.0'));
      await tester.pumpAndSettle();
      expect(controller.phase, UpdatePhase.installFailed);
      await tester.tap(find.text('Download and install 1.10.0'));
      await tester.pumpAndSettle();
      expect(controller.phase, UpdatePhase.opened);
    },
  );

  testWidgets(
    'settings opens history on demand, recovers from failure, and identifies the phone',
    (tester) async {
      final c = HistoryController()
        ..status = DesktopStatus({
          ...statusData(),
          'devices': [
            {
              'id': 'phone-a',
              'name': 'Test phone',
              'connected': false,
              'busy': false,
              'readOnly': true,
            },
          ],
        });
      addTearDown(c.dispose);
      await tester.pumpWidget(
        PhoneBridgeApp(controller: c, initialChinese: true),
      );
      await tester.tap(find.text('设置').first);
      await tester.pumpAndSettle();
      expect(find.text('检查更新'), findsOneWidget);
      expect(c.reads, 0);
      await tester.ensureVisible(find.text('调用记录'));
      await tester.tap(find.text('调用记录'));
      await tester.pumpAndSettle();
      expect(find.textContaining('无法读取调用记录'), findsOneWidget);
      await tester.ensureVisible(find.text('刷新'));
      await tester.tap(find.text('刷新'));
      await tester.pumpAndSettle();
      expect(find.text('暂无调用记录'), findsOneWidget);
      await tester.tap(find.text('刷新'));
      await tester.pumpAndSettle();
      expect(find.text('点击 · 失败'), findsOneWidget);
      expect(
        find.textContaining('Test phone · 42 ms · READ_ONLY'),
        findsOneWidget,
      );
    },
  );
}
