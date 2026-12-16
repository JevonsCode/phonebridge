import 'dart:convert';
import 'dart:ui' as ui;
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/rendering.dart';
import 'package:phonebridge_desktop/pairing_qr.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:phonebridge_desktop/app.dart';
import 'package:phonebridge_desktop/backend.dart';
import 'backend_test.dart' show statusData;

void main() {
  Future<String> fixture(String asset) async =>
      'data:image/png;base64,${base64Encode((await rootBundle.load(asset)).buffer.asUint8List())}';

  test(
    'status cache reuses only the current pairing image and drops invalid data',
    () {
      final data = {...statusData(), 'qr': 'data:image/png;base64,AA=='};
      final a = DesktopStatus(data);
      final b = DesktopStatus({...data, 'connected': false}, previous: a);
      expect(b.qr, same(a.qr));
      final c = DesktopStatus({
        ...data,
        'qr': 'data:image/png;base64,AQ==',
      }, previous: b);
      expect(c.qr, isNot(same(b.qr)));
      expect(
        DesktopStatus({
          ...data,
          'qr': 'data:image/png;base64,%%%',
        }, previous: c).qr,
        isNull,
      );
      expect(DesktopStatus(statusData(), previous: c).qr, isNull);
    },
  );

  for (final dialog in [false, true]) {
    testWidgets(
      'QR stays still through equivalent status polls, one transition on change (dialog $dialog)',
      (tester) async {
        tester.view.physicalSize = const Size(980, 1500);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final first = await fixture('assets/brand/logo.png');
        final next = await fixture('assets/android-download-qr.png');
        final c = DesktopController();
        addTearDown(c.dispose);
        void poll(String data) {
          c.status = DesktopStatus({
            ...statusData(),
            'connected': dialog,
            'qr': data,
          });
          c.changed();
        }

        poll(first);
        await tester.pumpWidget(PhoneBridgeApp(controller: c));
        await tester.pumpAndSettle();
        if (dialog) {
          await tester.tap(find.byKey(const Key('show-pairing-qr')));
          await tester.pumpAndSettle();
        }
        final area = find.byKey(
          Key(dialog ? 'phone-pairing-dialog' : 'phone-pairing-panel'),
        );
        final image = find.descendant(of: area, matching: find.byType(Image));
        final fade = find.descendant(
          of: area,
          matching: find.byKey(const Key('pairing-qr-fade')),
        );
        MemoryImage provider() =>
            tester.widget<Image>(image).image as MemoryImage;
        final original = provider();
        for (var i = 0; i < 3; i++) {
          poll(first);
          await tester.pump(const Duration(seconds: 2));
          expect(provider(), equals(original));
          expect(
            find.descendant(
              of: area,
              matching: find.byType(LinearProgressIndicator),
            ),
            findsNothing,
          );
        }
        expect(tester.widget<FadeTransition>(fade).opacity.value, 1);
        poll(next);
        await tester.pump();
        expect(image, findsOneWidget);
        expect(provider(), isNot(equals(original)));
        final current = provider();
        await tester.pump(const Duration(milliseconds: 80));
        final opacity = tester.widget<FadeTransition>(fade).opacity.value;
        expect(opacity, greaterThan(0));
        expect(opacity, lessThan(1));
        poll(next);
        await tester.pump(const Duration(milliseconds: 160));
        expect(provider(), equals(current));
        expect(tester.widget<FadeTransition>(fade).opacity.value, 1);
        await tester.pumpWidget(const SizedBox());
      },
    );
  }

  testWidgets(
    'only an actual pairing deadline displays progress and an expired code is hidden',
    (tester) async {
      final png = await fixture('assets/brand/logo.png');
      final c = DesktopController();
      addTearDown(c.dispose);
      final now = DateTime.now().millisecondsSinceEpoch;
      void poll(int start, int end) {
        c.status = DesktopStatus({
          ...statusData(),
          'qr': png,
          'qrIssuedAt': start,
          'qrExpiresAt': end,
        });
        c.changed();
      }

      poll(now - 30000, now + 30000);
      await tester.pumpWidget(PhoneBridgeApp(controller: c));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('show-pairing-qr')));
      await tester.pumpAndSettle();
      final dialog = find.byKey(const Key('phone-pairing-dialog'));
      final bar = find.descendant(
        of: dialog,
        matching: find.byType(LinearProgressIndicator),
      );
      expect(bar, findsOneWidget);
      expect(
        tester.widget<LinearProgressIndicator>(bar).value,
        closeTo(.5, .05),
      );
      poll(now - 60000, now - 1);
      await tester.pump();
      expect(
        find.descendant(of: dialog, matching: find.byType(Image)),
        findsNothing,
      );
      expect(bar, findsNothing);
      expect(find.text('Pairing code expired'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'equal PNG payloads keep every visible QR pixel on the first frame of each refresh',
    (tester) async {
      final raw = await rootBundle.load('assets/android-download-qr.png');
      final bytes = raw.buffer.asUint8List(
        raw.offsetInBytes,
        raw.lengthInBytes,
      );
      final boundary = GlobalKey();
      await tester.pumpWidget(const MaterialApp(home: SizedBox()));
      final context = tester.element(find.byType(SizedBox).last);
      await tester.runAsync(() => precacheImage(MemoryImage(bytes), context));
      Future<void> display(Uint8List png) => tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: RepaintBoundary(
              key: boundary,
              child: PairingQr(bytes: png, size: 240, zh: true),
            ),
          ),
        ),
      );
      Future<Uint8List> pixels() async {
        final surface =
            boundary.currentContext!.findRenderObject()!
                as RenderRepaintBoundary;
        final data = await tester.runAsync(() async {
          final picture = await surface.toImage();
          try {
            final rgba = await picture.toByteData(
              format: ui.ImageByteFormat.rawRgba,
            );
            return rgba!.buffer.asUint8List();
          } finally {
            picture.dispose();
          }
        });
        return data!;
      }

      await display(bytes);
      await tester.pumpAndSettle();
      final baseline = await pixels();
      expect(baseline.length, 240 * 240 * 4);
      // The check must not pass on a blank image or undecoded placeholder.
      expect(baseline.where((b) => b < 60).length, greaterThan(10000));
      for (var poll = 0; poll < 3; poll++) {
        await tester.pump(const Duration(seconds: 2));
        await display(Uint8List.fromList(bytes));
        expect(listEquals(baseline, await pixels()), isTrue);
        await tester.pump(const Duration(milliseconds: 16));
        expect(listEquals(baseline, await pixels()), isTrue);
      }
      await tester.pumpWidget(const SizedBox());
    },
  );
}
