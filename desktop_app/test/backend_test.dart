import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:phonebridge_desktop/backend.dart';

const secret = 'abcdefghijklmnopqrstuvwxyz012345';
Map<String, dynamic> statusData() => {
  'connected': true,
  'unavailable': false,
  'address': '192.168.1.2',
  'port': 8767,
  'name': 'My computer',
  'networks': [
    {'name': 'Wi-Fi', 'address': '192.168.1.2'},
  ],
  'mcpConfiguration': {
    'mcpServers': {
      'phonebridge': {'command': 'PhoneBridgeMcp.exe'},
    },
  },
};

class FakeChild implements BackendProcess {
  final stdout = StreamController<List<int>>();
  final stderr = StreamController<List<int>>();
  final exit = Completer<int>();
  int terminations = 0;
  @override
  Stream<List<int>> get output => stdout.stream;
  @override
  Stream<List<int>> get errors => stderr.stream;
  @override
  Future<int> get exitCode => exit.future;
  @override
  void terminate() {
    terminations++;
    if (!exit.isCompleted) exit.complete(0);
    unawaited(stdout.close());
    unawaited(stderr.close());
  }

  @override
  void kill() => terminate();
  void ready(int port, {bool reused = false}) => stdout.add(
    utf8.encode(
      '${jsonEncode({'ready': true, 'dashboardUrl': 'http://127.0.0.1:$port/session/$secret', 'reusedClient': reused})}\n',
    ),
  );
}

void main() {
  test(
    'polling preserves a failed action until the next explicit attempt',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      var rejectAction = true;
      server.listen((r) async {
        if (r.method == 'POST' && rejectAction) {
          r.response.statusCode = 409;
          r.response.write(
            jsonEncode({
              'error': 'Disconnect the phone before changing networks.',
            }),
          );
        } else {
          r.response.write(jsonEncode(statusData()));
        }
        await r.response.close();
      });
      final child = FakeChild();
      final c = DesktopController(
        starter: () async {
          scheduleMicrotask(() => child.ready(server.port));
          return child;
        },
        pollInterval: const Duration(hours: 1),
      );
      addTearDown(c.dispose);
      await c.start();
      await c.mutate('network', {'address': '192.168.1.3'});
      await c.refresh();
      expect(
        c.failure?.detail,
        'Disconnect the phone before changing networks.',
      );
      rejectAction = false;
      await c.mutate('start');
      expect(c.failure, isNull);
      await c.shutdown();
    },
  );
  test(
    'native startup reports an actionable failure without losing its detail',
    () async {
      final child = FakeChild();
      final controller = DesktopController(
        starter: () async {
          scheduleMicrotask(() {
            child.stdout.add(
              utf8.encode(
                '${jsonEncode({'ready': false, 'error': 'Copy PhoneBridge.app to Applications before starting the service.'})}\n',
              ),
            );
          });
          return child;
        },
      );
      addTearDown(controller.dispose);
      await controller.start();
      expect(
        controller.failure?.detail,
        'Copy PhoneBridge.app to Applications before starting the service.',
      );
      expect(child.terminations, 1);
    },
  );

  test(
    'installed version reads bundle metadata including Windows BOM',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'phonebridge-version-',
      );
      addTearDown(() => root.delete(recursive: true));
      final manifest = File('${root.path}/package-manifest.json');
      expect(await readInstalledVersion(root: root.path), isNull);
      await manifest.writeAsString('\uFEFF{"version":"1.2.3-preview.4"}');
      expect(await readInstalledVersion(root: root.path), '1.2.3-preview.4');
      await manifest.writeAsString('{"version":"2.0.0"}');
      expect(await readInstalledVersion(root: root.path), '2.0.0');
      await manifest.writeAsString('{"version":null}');
      expect(await readInstalledVersion(root: root.path), isNull);
      await manifest.writeAsString('broken');
      expect(await readInstalledVersion(root: root.path), isNull);
    },
  );
  test(
    'operation history uses the session POST and accepts older journal rows',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final query = {'page': 2, 'pageSize': 25, 'query': 'state'};
      final requests = <Map<String, dynamic>>[];
      server.listen((request) async {
        if (request.uri.path.endsWith('/status')) {
          request.response.write(jsonEncode(statusData()));
        } else {
          expect(request.method, 'POST');
          expect(request.uri.path, '/session/$secret/operation-history');
          expect(request.headers.value('x-phonebridge-csrf'), secret);
          expect(
            request.headers.value('origin'),
            'http://127.0.0.1:${server.port}',
          );
          requests.add(jsonDecode(await utf8.decoder.bind(request).join()));
          request.response.write(
            jsonEncode({
              'operations': [
                {
                  'time': '2026-03-01T03:04:05Z',
                  'method': 'state',
                  'status': 'started',
                },
              ],
              'page': 2,
              'pageSize': 25,
              'total': 26,
              'totalDurationMs': 0,
              'controlDurationMs': null,
            }),
          );
        }
        await request.response.close();
      });
      final child = FakeChild();
      final c = DesktopController(
        starter: () async {
          scheduleMicrotask(() => child.ready(server.port));
          return child;
        },
      );
      addTearDown(c.dispose);
      await c.start();
      final data = await c.readOperationHistory(query);
      expect(requests, [query]);
      expect(data.page, 2);
      expect(data.pages, 2);
      expect(data.totalDurationMs, 0);
      expect(data.controlDurationMs, isNull);
      expect(data.rows.single['durationMs'], isNull);
      await c.shutdown();
    },
  );
  test('request deadlines allow time for OS LAN approval', () {
    final api = DashboardApi(
      DashboardSession('http://127.0.0.1:8123/session/$secret'),
    );
    expect(api.deadline('status'), const Duration(seconds: 5));
    expect(api.deadline('start'), const Duration(seconds: 30));
    expect(api.deadline('network'), const Duration(seconds: 30));
    expect(api.deadline('allow-lan'), const Duration(seconds: 90));
    api.close();
  });
  test('accepts only canonical explicit loopback session URLs', () {
    expect(
      DashboardSession('http://127.0.0.1:8123/session/$secret').secret,
      secret,
    );
    for (final raw in [
      'https://127.0.0.1:8123/session/$secret',
      'http://localhost:8123/session/$secret',
      'http://127.1:8123/session/$secret',
      'http://127.0.0.1/session/$secret',
      'http://127.0.0.1:08123/session/$secret',
      'http://127.0.0.1:65536/session/$secret',
      'http://127.0.0.1:0/session/$secret',
      'http://user@127.0.0.1:8123/session/$secret',
      'http://127.0.0.1:8123/session/$secret?x=1',
      'http://127.0.0.1:8123/session/$secret#x',
      'http://127.0.0.1:8123/session/$secret\n',
      'http://127.0.0.1:8123/%73ession/$secret',
      'http://127.0.0.1:8123/../session/$secret',
    ]) {
      expect(() => DashboardSession(raw), throwsFormatException);
    }
  });

  test(
    'POST supplies exact Origin and CSRF; MCP remains JSON object',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final requests = <String>[];
      server.listen((r) async {
        requests.add(r.method);
        expect(r.uri.path, startsWith('/session/$secret/'));
        if (r.method == 'POST') {
          expect(r.headers.value('origin'), 'http://127.0.0.1:${server.port}');
          expect(r.headers.value('x-phonebridge-csrf'), secret);
          expect(jsonDecode(await utf8.decoder.bind(r).join()), {
            'address': '192.168.1.3',
          });
        }
        r.response.write(jsonEncode(statusData()));
        await r.response.close();
      });
      final api = DashboardApi(
        DashboardSession('http://127.0.0.1:${server.port}/session/$secret'),
      );
      expect(
        DesktopStatus(await api.request('status')).mcpConfiguration,
        isA<Map<String, dynamic>>(),
      );
      await api.request('network', body: {'address': '192.168.1.3'});
      expect(requests, ['GET', 'POST']);
      api.close();
      await server.close(force: true);
    },
  );

  test(
    'redirects are never followed and error capabilities are redacted',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      var calls = 0;
      server.listen((r) async {
        calls++;
        r.response.statusCode = 302;
        r.response.headers.set(
          'location',
          'http://127.0.0.1:${server.port}/stolen',
        );
        await r.response.close();
      });
      final api = DashboardApi(
        DashboardSession('http://127.0.0.1:${server.port}/session/$secret'),
      );
      await expectLater(
        api.request('status'),
        throwsA(
          isA<BackendFailure>().having((e) => e.code, 'code', 'redirect'),
        ),
      );
      expect(calls, 1);
      expect(safeDetail('failed /session/$secret'), isNull);
      expect(safeDetail('Bearer secret'), isNull);
      api.close();
      await server.close(force: true);
    },
  );

  test('network requests have a bounded total timeout', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((_) {});
    final api = DashboardApi(
      DashboardSession('http://127.0.0.1:${server.port}/session/$secret'),
      timeout: const Duration(milliseconds: 30),
    );
    await expectLater(
      api.request('status'),
      throwsA(isA<BackendFailure>().having((e) => e.code, 'code', 'timeout')),
    );
    api.close();
    await server.close(force: true);
  });

  for (final reused in [false, true]) {
    test(
      'ready child reuse=$reused survives exit and cleanup respects ownership',
      () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((r) async {
          r.response.write(jsonEncode(statusData()));
          await r.response.close();
        });
        final child = FakeChild();
        final controller = DesktopController(
          starter: () async {
            scheduleMicrotask(() {
              child.ready(server.port, reused: reused);
              if (reused) {
                child.exit.complete(0);
                unawaited(child.stdout.close());
                unawaited(child.stderr.close());
              }
            });
            return child;
          },
        );
        await controller.start();
        expect(controller.status?.connected, true);
        expect(controller.failure, isNull);
        await controller.shutdown();
        expect(child.terminations, reused ? 0 : 1);
        controller.dispose();
        await server.close(force: true);
      },
    );
  }

  test(
    'startup failure and oversized stdout fail visibly and clean own child',
    () async {
      final child = FakeChild();
      final controller = DesktopController(
        starter: () async {
          scheduleMicrotask(() => child.stdout.add(List.filled(65537, 65)));
          return child;
        },
      );
      await controller.start();
      expect(controller.failure?.code, 'session');
      expect(controller.starting, false);
      expect(child.terminations, 1);
      controller.dispose();
    },
  );

  test('closing during process creation terminates the late child', () async {
    final launch = Completer<BackendProcess>();
    final creating = Completer<void>();
    final child = FakeChild();
    final controller = DesktopController(
      starter: () {
        creating.complete();
        return launch.future;
      },
    );
    final starting = controller.start();
    await creating.future;
    await controller.shutdown();
    launch.complete(child);
    await starting;
    expect(child.terminations, 1);
    controller.dispose();
  });

  test('polling does not overlap; mutations are serialized', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var gets = 0, posts = 0;
    server.listen((r) async {
      if (r.method == 'POST') {
        posts++;
      } else {
        gets++;
      }
      await Future<void>.delayed(const Duration(milliseconds: 30));
      r.response.write(jsonEncode(statusData()));
      await r.response.close();
    });
    final child = FakeChild();
    final controller = DesktopController(
      starter: () async {
        scheduleMicrotask(() => child.ready(server.port));
        return child;
      },
      pollInterval: const Duration(hours: 1),
    );
    await controller.start();
    await Future.wait([
      controller.refresh(),
      controller.refresh(),
      controller.refresh(),
    ]);
    expect(gets, 2);
    await Future.wait([controller.mutate('start'), controller.mutate('start')]);
    expect(posts, 1);
    await controller.shutdown();
    controller.dispose();
    await server.close(force: true);
  });
}
