import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

/// A capability is accepted only in its canonical loopback representation.
class DashboardSession {
  DashboardSession(String raw) {
    final match = RegExp(
      r'^http://127\.0\.0\.1:([1-9][0-9]{0,4})/session/([A-Za-z0-9_-]{32})$',
    ).firstMatch(raw);
    if (match == null ||
        match.end != raw.length ||
        int.parse(match[1]!) > 65535) {
      throw const FormatException('Invalid local dashboard session');
    }
    uri = Uri.parse(raw);
    secret = match[2]!;
  }
  late final Uri uri;
  late final String secret;
  String get origin => 'http://127.0.0.1:${uri.port}';
}

class BackendFailure implements Exception {
  const BackendFailure(this.code, [this.detail]);
  final String code;
  final String? detail;
  @override
  String toString() => code; // Never include capability URLs in diagnostics.
}

String? safeDetail(Object? value) {
  if (value is! String ||
      value.length > 1200 ||
      RegExp(r'/session/|bearer|token', caseSensitive: false).hasMatch(value)) {
    return null;
  }
  return value;
}

abstract class BackendProcess {
  Stream<List<int>> get output;
  Stream<List<int>> get errors;
  Future<int> get exitCode;
  void terminate();
  void kill();
}

class NativeBackendProcess implements BackendProcess {
  NativeBackendProcess(this.process);
  final Process process;
  @override
  Stream<List<int>> get output => process.stdout;
  @override
  Stream<List<int>> get errors => process.stderr;
  @override
  Future<int> get exitCode => process.exitCode;
  @override
  void terminate() => process.kill();
  @override
  void kill() => process.kill(ProcessSignal.sigkill);
}

typedef ProcessStarter = Future<BackendProcess> Function();

String bundledRoot() {
  final executable = File(Platform.resolvedExecutable).parent;
  return Platform.isMacOS
      ? Directory('${executable.path}/../Resources').absolute.path
      : executable.path;
}

Future<String?> readInstalledVersion({String? root}) async {
  try {
    final text = await File(
      '${root ?? bundledRoot()}/package-manifest.json',
    ).readAsString();
    final manifest = jsonDecode(text.replaceFirst(RegExp(r'^\uFEFF'), ''));
    final version = manifest is Map ? manifest['version'] : null;
    return version is String &&
            RegExp(r'^\d+\.\d+\.\d+(?:[-+][0-9A-Za-z.-]+)*$').hasMatch(version)
        ? version
        : null;
  } catch (_) {
    return null;
  }
}

Future<BackendProcess> startBundledBackend() async {
  final root = bundledRoot();
  final node = '$root/runtime/${Platform.isWindows ? 'node.exe' : 'node'}';
  final entry = '$root/desktop/${Platform.isMacOS ? 'macos/' : ''}server.mjs';
  if (!await File(node).exists() || !await File(entry).exists()) {
    throw const BackendFailure('runtime');
  }
  return NativeBackendProcess(
    await Process.start(node, [
      entry,
      '--native-window',
    ], workingDirectory: root),
  );
}

class DashboardApi {
  DashboardApi(this.session, {HttpClient? client, this.timeout})
    : _http = client ?? HttpClient();
  final DashboardSession session;
  final HttpClient _http;
  final Duration? timeout;
  Duration deadline(String route) =>
      timeout ??
      Duration(
        seconds: route == 'relay-cloud'
            ? 190
            : route == 'send-file'
            ? 305
            : route == 'allow-lan'
            ? 90
            : route == 'status'
            ? 5
            : 30,
      );
  bool _closed = false;

  Future<Map<String, dynamic>> request(
    String route, {
    Map<String, dynamic>? body,
  }) async {
    if (_closed ||
        ![
          'status',
          'operations',
          'operation-history',
          'start',
          'network',
          'relay',
          'relay-cloud',
          'iphone',
          'allow-lan',
          'send-file',
          'cancel-file',
          'device-management',
          'usb-pair',
        ].contains(route)) {
      throw const BackendFailure('unavailable');
    }
    HttpClientRequest? active;
    Future<Map<String, dynamic>> perform() async {
      final request = await _http.openUrl(
        body == null ? 'GET' : 'POST',
        Uri.parse('${session.uri}/$route'),
      );
      active = request;
      request.followRedirects = false;
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      if (body != null) {
        request.headers.set('Origin', session.origin);
        request.headers.set('X-PhoneBridge-CSRF', session.secret);
        request.headers.contentType = ContentType.json;
        request.write(jsonEncode(body));
      }
      final response = await request.close();
      if (response.statusCode >= 300 && response.statusCode < 400) {
        throw const BackendFailure('redirect');
      }
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in response) {
        bytes.add(chunk);
        if (bytes.length > 2000000) {
          request.abort();
          throw const BackendFailure('response');
        }
      }
      final data = jsonDecode(utf8.decode(bytes.takeBytes()));
      if (data is! Map<String, dynamic>) throw const BackendFailure('response');
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw BackendFailure('request', safeDetail(data['error']));
      }
      return data;
    }

    try {
      return await perform().timeout(
        deadline(route),
        onTimeout: () {
          active?.abort();
          throw const BackendFailure('timeout');
        },
      );
    } on BackendFailure {
      rethrow;
    } catch (_) {
      throw const BackendFailure('unavailable');
    }
  }

  void close() {
    _closed = true;
    _http.close(force: true);
  }
}

class DesktopDevice {
  DesktopDevice(Map data) {
    if (data['id'] is! String ||
        (data['id'] as String).isEmpty ||
        data['name'] is! String ||
        data['connected'] is! bool ||
        data['busy'] is! bool ||
        data['readOnly'] is! bool) {
      throw const BackendFailure('response');
    }
    id = data['id'];
    name = data['name'];
    if ((data['paused'] != null && data['paused'] is! bool) ||
        (data['modelName'] != null && data['modelName'] is! String)) {
      throw const BackendFailure('response');
    }
    preferred = data['preferred'] == true;
    viaRelay = data['viaRelay'] == true;
    fileStreaming =
        data['capabilities'] is List &&
        (data['capabilities'] as List).contains('file_stream_v2');
    paused = data['paused'] == true;
    modelName = data['modelName'] as String?;
    connected = data['connected'];
    busy = data['busy'];
    readOnly = data['readOnly'];
    isIPhone =
        data['capabilities'] is List &&
        (data['capabilities'] as List).contains('ios');
    if ((data['connectionId'] != null && data['connectionId'] is! String) ||
        (data['controlling'] != null && data['controlling'] is! bool) ||
        (data['controlOwnerName'] != null &&
            data['controlOwnerName'] is! String)) {
      throw const BackendFailure('response');
    }
    connectionId = data['connectionId'] as String?;
    controlling = data['controlling'] == true;
    controlOwnerName = data['controlOwnerName'] as String?;
    final count = data['waitingCount'];
    if (count != null && (count is! int || count < 0 || count > 64)) {
      throw const BackendFailure('response');
    }
    waitingCount = count as int? ?? 0;
    final rawTransfer = data['transfer'];
    if (rawTransfer != null &&
        (rawTransfer is! Map ||
            rawTransfer['name'] is! String ||
            rawTransfer['state'] is! String)) {
      throw const BackendFailure('response');
    }
    transfer = data['transfer'] is Map
        ? Map<String, dynamic>.from(data['transfer'])
        : null;
  }
  late final String id, name;
  late final String? modelName;
  late final bool paused, preferred, viaRelay;
  late final bool fileStreaming;
  bool get supportsFiles => !isIPhone && (!viaRelay || fileStreaming);
  late final bool connected, busy, readOnly, isIPhone;
  late final String? connectionId, controlOwnerName;
  late final bool controlling;
  late final int waitingCount;
  late final Map<String, dynamic>? transfer;
  String get displayName => name.isEmpty ? id : name;
}

class RelayRoom {
  const RelayRoom(this.id, this.name, this.state, this.deviceId);
  final String id, name, state;
  final String? deviceId;
}

class DesktopStatus {
  DesktopStatus(Map<String, dynamic> data, {DesktopStatus? previous}) {
    if (data['connected'] is! bool ||
        data['address'] is! String ||
        data['port'] is! int) {
      throw const BackendFailure('response');
    }
    connected = data['connected'];
    if (data['devices'] != null && data['devices'] is! List) {
      throw const BackendFailure('response');
    }
    devices = (data['devices'] as List? ?? []).map((value) {
      if (value is! Map) throw const BackendFailure('response');
      return DesktopDevice(value);
    }).toList();
    if (devices.map((d) => d.id).toSet().length != devices.length) {
      throw const BackendFailure('response');
    }
    unavailable = data['unavailable'] == true;
    address = data['address'];
    port = data['port'];
    name = data['name'] is String ? data['name'] : 'PhoneBridge';
    error = safeDetail(data['error']);
    transfer = data['transfer'] is Map
        ? Map<String, dynamic>.from(data['transfer'])
        : null;
    networks = (data['networks'] is List ? data['networks'] as List : [])
        .whereType<Map>()
        .where((n) => n['address'] is String && n['name'] is String)
        .map(
          (n) => (address: n['address'] as String, name: n['name'] as String),
        )
        .toList();
    usb = UsbSummary(data['usb'] is Map ? data['usb'] as Map : const {});
    mcpConfiguration = data['mcpConfiguration'] is Map<String, dynamic>
        ? data['mcpConfiguration']
        : null;
    if (data['iphone'] is Map) {
      iphone = Map<String, dynamic>.from(data['iphone']);
    }
    final relay = data['relay'];
    if (relay is Map &&
        relay['baseUrl'] is String &&
        relay['state'] is String) {
      relayUrl = relay['baseUrl'] as String;
      relayState = relay['state'] as String;
      if (relay['cloudRole'] is String) cloudRole = relay['cloudRole'];
      final id = relay['roomId'];
      if (id is String && RegExp(r'^[0-9a-f]{64}$').hasMatch(id)) {
        relayRoomId = id;
        if (relay['rooms'] is List) {
          for (final room in relay['rooms'] as List) {
            if (room is! Map ||
                room['roomId'] is! String ||
                !RegExp(r'^[0-9a-f]{64}$').hasMatch(room['roomId']) ||
                room['state'] is! String) {
              continue;
            }
            relayRooms.add(
              RelayRoom(
                room['roomId'],
                room['name'] is String ? room['name'] : '',
                room['state'],
                room['deviceId'] is String ? room['deviceId'] : null,
              ),
            );
          }
        }
        pairingRoom =
            relayRooms
                .where((r) => r.id == relay['pairingRoomId'])
                .firstOrNull ??
            relayRooms.firstOrNull;
      }
    }
    final rawQr = data['qr'];
    if (rawQr is String &&
        rawQr.startsWith('data:image/png;base64,') &&
        rawQr.length < 1400000) {
      try {
        // Reuse the same image through status-only polls, scoped to this controller.
        if (previous != null && rawQr == previous._encodedQr) {
          _encodedQr = previous._encodedQr;
          qr = previous.qr;
        } else {
          qr = base64Decode(rawQr.substring(22));
          _encodedQr = rawQr;
        }
        if (data['qrIssuedAt'] is int) qrIssuedAt = data['qrIssuedAt'];
        if (data['qrExpiresAt'] is int) qrExpiresAt = data['qrExpiresAt'];
      } catch (_) {
        qr = null;
      }
    }
  }
  late final bool connected, unavailable;
  late final String address, name;
  late final int port;
  late final String? error;
  late final Map<String, dynamic>? transfer;
  late final List<DesktopDevice> devices;
  late final List<({String address, String name})> networks;
  late final Map<String, dynamic>? mcpConfiguration;
  late final UsbSummary usb;
  Map<String, dynamic>? iphone;
  final relayRooms = <RelayRoom>[];
  RelayRoom? pairingRoom;
  String? relayUrl, relayState, relayRoomId, cloudRole;
  bool get relayActive =>
      relayState != 'paused' && relayUrl?.isNotEmpty == true;
  String? _encodedQr;
  Uint8List? qr;
  int? qrIssuedAt, qrExpiresAt;
}

/// USB quick connect state reported by the always-on service (adb + reverse tunnel).
class UsbSummary {
  UsbSummary(Map data)
    : available = data['available'] == true,
      adbFound = data['adbFound'] == true,
      serviceOutdated = data['serviceOutdated'] == true,
      phones = (data['phones'] is List ? data['phones'] as List : const [])
          .whereType<Map>()
          .where(
            (p) =>
                p['serial'] is String &&
                RegExp(r'^[A-Za-z0-9._:-]{1,128}$').hasMatch(p['serial']) &&
                p['state'] is String,
          )
          .map(
            (p) => UsbPhone(
              serial: p['serial'] as String,
              state: p['state'] as String,
              model: p['model'] is String ? p['model'] as String : null,
              appVersion: p['appVersion'] is String
                  ? p['appVersion'] as String
                  : null,
            ),
          )
          .toList();
  final bool available, adbFound, serviceOutdated;
  final List<UsbPhone> phones;
}

class UsbPhone {
  const UsbPhone({
    required this.serial,
    required this.state,
    this.model,
    this.appVersion,
  });
  final String serial, state;
  final String? model, appVersion;
  String get displayName => model?.isNotEmpty == true ? model! : serial;
  bool get canRequestPairing =>
      const {'unknown', 'pairing_requested', 'waiting'}.contains(state);
}

class OperationHistoryPage {
  OperationHistoryPage(Map<String, dynamic> response) {
    final entries = response['operations'];
    if (entries is! List ||
        entries.any(
          (row) =>
              row is! Map<String, dynamic> ||
              row['method'] is! String ||
              row['status'] is! String ||
              row['time'] is! String ||
              DateTime.tryParse(row['time']) == null ||
              (row['deviceId'] != null && row['deviceId'] is! String) ||
              (row['durationMs'] != null &&
                  (row['durationMs'] is! int || row['durationMs'] < 0)),
        )) {
      throw const BackendFailure('response');
    }
    int number(String key, {int min = 0}) {
      final value = response[key];
      if (value is! int || value < min) throw const BackendFailure('response');
      return value;
    }

    rows = entries.cast<Map<String, dynamic>>();
    page = number('page', min: 1);
    pageSize = number('pageSize', min: 1);
    total = number('total');
    totalDurationMs = response['totalDurationMs'] == null
        ? null
        : number('totalDurationMs');
    controlDurationMs = response['controlDurationMs'] == null
        ? null
        : number('controlDurationMs');
  }
  late final List<Map<String, dynamic>> rows;
  late final int page, pageSize, total;
  late final int? totalDurationMs, controlDurationMs;
  int get pages => total == 0 ? 1 : (total + pageSize - 1) ~/ pageSize;
}

class DesktopController extends ChangeNotifier {
  DesktopController({
    ProcessStarter? starter,
    this.installedVersion,
    this.startupTimeout = const Duration(seconds: 35),
    this.pollInterval = const Duration(seconds: 2),
  }) : _starter = starter ?? startBundledBackend;
  final ProcessStarter _starter;
  final Duration startupTimeout, pollInterval;
  BackendProcess? _process;
  DashboardApi? _api;
  Timer? _timer;
  StreamSubscription<List<int>>? _stdout, _stderr;
  bool _disposed = false, _polling = false, _owned = false;
  int _generation = 0;
  bool starting = false, mutating = false;
  bool _preparingFile = false;
  final String? installedVersion;
  DesktopStatus? status;
  BackendFailure? _connectionFailure, _actionFailure;
  BackendFailure? get failure => _connectionFailure ?? _actionFailure;
  bool get connectionFailed => _connectionFailure != null;
  void dismissActionFailure() {
    _actionFailure = null;
    changed();
  }

  bool get ready => _api != null;
  void changed() {
    if (!_disposed) notifyListeners();
  }

  Future<void> start() async {
    if (starting || _disposed || mutating) return;
    starting = true;
    _connectionFailure = null;
    _actionFailure = null;
    status = null;
    changed();
    final generation = ++_generation;
    await _cleanup();
    try {
      final child = await _starter();
      if (_disposed || generation != _generation) {
        child.terminate();
        return;
      }
      _process = child;
      _owned = true;
      final ready = Completer<DashboardSession>();
      final buffer = <int>[];
      _stderr = child.errors.listen((_) {}, onError: (_) {});
      _stdout = child.output.listen(
        (chunk) {
          if (ready.isCompleted) return;
          buffer.addAll(chunk);
          if (buffer.length > 65536) {
            ready.completeError(const BackendFailure('session'));
            return;
          }
          final newline = buffer.indexOf(10);
          if (newline < 0) return;
          try {
            final data = jsonDecode(utf8.decode(buffer.sublist(0, newline)));
            if (data is Map && data['ready'] == false) {
              ready.completeError(
                BackendFailure('startup', safeDetail(data['error'])),
              );
              return;
            }
            if (data is! Map ||
                data['ready'] != true ||
                data['dashboardUrl'] is! String) {
              throw const BackendFailure('session');
            }
            final session = DashboardSession(data['dashboardUrl']);
            _owned = data['reusedClient'] != true;
            ready.complete(session);
          } catch (_) {
            ready.completeError(const BackendFailure('session'));
          }
        },
        onError: (_) {
          if (!ready.isCompleted) {
            ready.completeError(const BackendFailure('startup'));
          }
        },
        onDone: () {
          if (!ready.isCompleted) {
            ready.completeError(const BackendFailure('startup'));
          }
        },
      );
      // EOF owns startup failure; stdout can deliver its ready line after exitCode.
      unawaited(child.exitCode.then((_) {}));
      final session = await ready.future.timeout(
        startupTimeout,
        onTimeout: () => throw const BackendFailure('timeout'),
      );
      if (_disposed || generation != _generation) return;
      _api = DashboardApi(session);
      starting = false;
      await refresh();
      if (!_disposed && generation == _generation) {
        _timer = Timer.periodic(pollInterval, (_) => unawaited(refresh()));
      }
    } catch (error) {
      if (!_disposed && generation == _generation) {
        _connectionFailure = error is BackendFailure
            ? error
            : const BackendFailure('runtime');
        await _cleanup();
      }
    } finally {
      if (!_disposed && generation == _generation) {
        starting = false;
        changed();
      }
    }
  }

  Future<void> refresh() async {
    if (_disposed || _polling || mutating || _api == null) return;
    _polling = true;
    final generation = _generation;
    try {
      final next = DesktopStatus(
        await _api!.request('status'),
        previous: status,
      );
      if (!_disposed && generation == _generation) {
        status = next;
        _connectionFailure = null;
      }
    } catch (e) {
      if (!_disposed && generation == _generation) {
        _connectionFailure = e is BackendFailure
            ? e
            : const BackendFailure('response');
      }
    } finally {
      _polling = false;
      changed();
    }
  }

  Future<OperationHistoryPage> readOperationHistory(
    Map<String, dynamic> query,
  ) async {
    final api = _api;
    if (api == null) throw const BackendFailure('unavailable');
    final result = await api.request('operation-history', body: query);
    if (_disposed || api != _api) throw const BackendFailure('unavailable');
    return OperationHistoryPage(result);
  }

  Future<Map<String, dynamic>> relayCloud(
    String action, [
    Map<String, String> inputs = const {},
  ]) async {
    final api = _api;
    if (_disposed || api == null || mutating) {
      throw const BackendFailure('unavailable');
    }
    try {
      final result = await api.request(
        'relay-cloud',
        body: {'action': action, ...inputs},
      );
      if (_disposed || api != _api) throw const BackendFailure('unavailable');
      if (action == 'deploy' || action == 'join' || action == 'restore') {
        await refresh();
      }
      return result;
    } finally {
      if (!_disposed) changed();
    }
  }

  Future<void> mutate(
    String route, [
    Map<String, dynamic> body = const {},
  ]) async {
    if (_disposed || mutating || _api == null) return;
    // Preparing a large local snapshot must not block status polling or cancellation.
    final preparing = route == 'send-file';
    if (preparing) {
      if (_preparingFile) return;
      _preparingFile = true;
    } else {
      mutating = true;
    }
    _actionFailure = null;
    changed();
    try {
      await _api!.request(route, body: body);
    } catch (e) {
      if (!_disposed) {
        _actionFailure = e is BackendFailure
            ? e
            : const BackendFailure('request');
      }
    } finally {
      if (preparing) {
        _preparingFile = false;
      } else {
        mutating = false;
      }
      changed();
    }
    if (_actionFailure == null) await refresh();
  }

  Future<void> _cleanup() async {
    _timer?.cancel();
    _timer = null;
    _api?.close();
    _api = null;
    final child = _process;
    _process = null;
    if (_owned && child != null) {
      child.terminate();
      try {
        await child.exitCode.timeout(const Duration(seconds: 2));
      } catch (_) {
        child.kill();
      }
    }
    await _stdout?.cancel();
    await _stderr?.cancel();
    _stdout = null;
    _stderr = null;
  }

  Future<void> shutdown() async {
    if (_disposed) return;
    _disposed = true;
    ++_generation;
    await _cleanup();
  }

  @override
  void dispose() {
    unawaited(shutdown());
    super.dispose();
  }
}
