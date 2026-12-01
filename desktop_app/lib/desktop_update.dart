import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:pub_semver/pub_semver.dart';

const _repository = 'JevonsCode/phonebridge';
const _timeout = Duration(seconds: 20);

String installerSuffix(Abi abi) => switch (abi) {
  Abi.macosArm64 => 'macos-arm64.dmg',
  Abi.macosX64 => 'macos-x64.dmg',
  Abi.windowsX64 => 'windows-setup.exe',
  _ => throw UnsupportedError('Unsupported desktop architecture'),
};

class DesktopRelease {
  const DesktopRelease._(
    this.version,
    this.name,
    this.url,
    this.size,
    this.digest,
  );
  final Version version;
  final String name, digest;
  final Uri url;
  final int size;
}

DesktopRelease? newestInstaller(
  List<dynamic> releases,
  String suffix, [
  DesktopRelease? newest,
]) {
  for (final release in releases.whereType<Map>()) {
    if (release['draft'] != false || release['prerelease'] != false) continue;
    final tag = release['tag_name'];
    if (tag is! String) continue;
    final match = RegExp(r'^(?:desktop-)?v(\d+\.\d+\.\d+)$').firstMatch(tag);
    if (match == null) continue;
    final version = Version.parse(match[1]!);
    if (newest != null && newest.version >= version) continue;
    final name = 'phonebridge-$version-$suffix';
    final official = Uri.https(
      'github.com',
      '/$_repository/releases/download/$tag/$name',
    );
    final assets = (release['assets'] as List).whereType<Map>().where(
      (a) => a['name'] == name,
    );
    if (assets.isEmpty) continue;
    final asset = assets.single;
    final digest = asset['digest'];
    final size = asset['size'];
    if (asset['state'] != 'uploaded' ||
        asset['browser_download_url'] != official.toString() ||
        size is! int ||
        size <= 0 ||
        size > 2147483647 ||
        digest is! String ||
        !RegExp(r'^sha256:[a-f0-9]{64}$').hasMatch(digest)) {
      throw const FormatException('Invalid official installer metadata');
    }
    newest = DesktopRelease._(
      version,
      name,
      official,
      size,
      digest.substring(7),
    );
  }
  return newest;
}

Future<DesktopRelease?> checkDesktopUpdate(String installed) async {
  final current = Version.parse(installed);
  final suffix = installerSuffix(Abi.current());
  final client = HttpClient()..connectionTimeout = _timeout;
  try {
    DesktopRelease? newest;
    for (var page = 1; ; page++) {
      final uri = Uri.https('api.github.com', '/repos/$_repository/releases', {
        'per_page': '30',
        'page': '$page',
      });
      final request = await client.getUrl(uri).timeout(_timeout);
      request.followRedirects = false;
      request.headers.set('Accept', 'application/vnd.github+json');
      final response = await request.close().timeout(_timeout);
      if (response.statusCode != 200) {
        throw HttpException('Release feed unavailable');
      }
      final bytes = <int>[];
      await for (final chunk in response.timeout(_timeout)) {
        if (bytes.length + chunk.length > 8 * 1024 * 1024) {
          throw const FormatException('Release feed too large');
        }
        bytes.addAll(chunk);
      }
      final releases = jsonDecode(utf8.decode(bytes)) as List;
      newest = newestInstaller(releases, suffix, newest);
      if (releases.length < 30) break;
    }
    if (newest == null) throw const FormatException('No compatible installer');
    return newest.version > current ? newest : null;
  } finally {
    client.close(force: true);
  }
}

Future<void> writeVerifiedInstaller(
  DesktopRelease release,
  File file,
  Stream<List<int>> bytes,
  void Function(double) progress,
) async {
  var received = 0;
  final output = await file.open(mode: FileMode.write);
  try {
    await for (final chunk in bytes) {
      received += chunk.length;
      if (received > release.size) {
        throw const FormatException('Installer exceeds published size');
      }
      await output.writeFrom(chunk);
      progress(received / release.size);
    }
  } finally {
    await output.close();
  }
  if (received != release.size ||
      (await sha256.bind(file.openRead()).first).toString() != release.digest) {
    throw const FormatException('Installer integrity check failed');
  }
}

Future<void> installDesktopUpdate(
  DesktopRelease release,
  void Function(double) progress,
) async {
  final dir = await Directory.systemTemp.createTemp('phonebridge-update-');
  final file = File('${dir.path}/${release.name}');
  final client = HttpClient()..connectionTimeout = _timeout;
  try {
    final request = await client.getUrl(release.url).timeout(_timeout);
    final response = await request.close().timeout(_timeout);
    if (response.statusCode != 200) throw HttpException('Download unavailable');
    await writeVerifiedInstaller(
      release,
      file,
      response.timeout(_timeout),
      progress,
    );
    // Keep the OS's normal downloaded-app confirmation when handing off the verified package.
    final ProcessResult opened;
    if (Platform.isMacOS) {
      final stamp = (DateTime.now().millisecondsSinceEpoch ~/ 1000)
          .toRadixString(16);
      final marked = await Process.run('/usr/bin/xattr', [
        '-w',
        'com.apple.quarantine',
        '0083;$stamp;PhoneBridge;',
        file.path,
      ]);
      if (marked.exitCode != 0) {
        throw const FileSystemException('Could not mark downloaded installer');
      }
      opened = await Process.run('/usr/bin/open', [file.path]);
    } else if (Platform.isWindows) {
      await File(
        '${file.path}:Zone.Identifier',
      ).writeAsString('[ZoneTransfer]\r\nZoneId=3\r\n');
      final system = Platform.environment['SystemRoot']!;
      opened = await Process.run(
        '$system/System32/WindowsPowerShell/v1.0/powershell.exe',
        [
          '-NoProfile',
          '-NonInteractive',
          '-Command',
          r'Start-Process -FilePath $env:PHONEBRIDGE_UPDATE_FILE -ErrorAction Stop',
        ],
        environment: {'PHONEBRIDGE_UPDATE_FILE': file.path},
      );
    } else {
      throw UnsupportedError('Unsupported platform');
    }
    if (opened.exitCode != 0) {
      throw const FileSystemException('Could not open installer');
    }
  } catch (_) {
    await dir.delete(recursive: true);
    rethrow;
  } finally {
    client.close(force: true);
  }
}
