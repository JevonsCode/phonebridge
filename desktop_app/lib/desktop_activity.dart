import 'dart:io';

import 'package:flutter/material.dart';
import 'desktop_update.dart';

typedef Translate = String Function(String, String);

enum UpdatePhase {
  idle,
  checking,
  current,
  available,
  downloading,
  opened,
  checkFailed,
  installFailed,
}

class UpdateController extends ChangeNotifier {
  UpdateController({
    this.check = checkDesktopUpdate,
    this.install = installDesktopUpdate,
  });
  final Future<DesktopRelease?> Function(String) check;
  final Future<void> Function(DesktopRelease, void Function(double)) install;
  UpdatePhase phase = UpdatePhase.idle;
  DesktopRelease? release;
  int percent = 0;
  bool _disposed = false;
  bool get busy =>
      phase == UpdatePhase.checking || phase == UpdatePhase.downloading;

  void _set(UpdatePhase value) {
    phase = value;
    if (!_disposed) notifyListeners();
  }

  Future<void> run(String installed) async {
    if (busy) return;
    if (phase == UpdatePhase.available || phase == UpdatePhase.installFailed) {
      percent = 0;
      _set(UpdatePhase.downloading);
      try {
        await install(release!, (progress) {
          final value = (progress * 100).floor();
          if (value != percent) {
            percent = value;
            _set(UpdatePhase.downloading);
          }
        });
        _set(UpdatePhase.opened);
      } catch (_) {
        _set(UpdatePhase.installFailed);
      }
      return;
    }
    _set(UpdatePhase.checking);
    try {
      release = await check(installed);
      _set(release == null ? UpdatePhase.current : UpdatePhase.available);
    } catch (_) {
      _set(UpdatePhase.checkFailed);
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

class DesktopUpdateButton extends StatelessWidget {
  const DesktopUpdateButton({
    required this.controller,
    required this.version,
    required this.t,
    super.key,
  });
  final UpdateController controller;
  final String? version;
  final Translate t;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller,
    builder: (context, _) {
      final phase = controller.phase;
      final target = controller.release?.version;
      final status = switch (phase) {
        UpdatePhase.current => t('已是最新桌面版', 'Your desktop app is up to date.'),
        UpdatePhase.available => t(
          '桌面版 $target 可用',
          'Desktop version $target is available.',
        ),
        UpdatePhase.checkFailed => t(
          '检查失败，请确认能访问 GitHub 后重试。',
          'Could not check for updates. Check your connection to GitHub and retry.',
        ),
        UpdatePhase.installFailed => t(
          '下载安装包、校验或打开时出错，请重试。',
          'Could not download, verify or open the installer. Please retry.',
        ),
        UpdatePhase.opened =>
          Platform.isMacOS
              ? t(
                  '安装包已打开。将 PhoneBridge 拖到「应用程序」，然后重新打开。',
                  'Drag PhoneBridge to Applications in the opened disk image, then reopen it.',
                )
              : t(
                  '安装程序已打开，请按提示完成升级。',
                  'Follow the instructions in the installer to finish the update.',
                ),
        _ => null,
      };
      final action = switch (phase) {
        UpdatePhase.available || UpdatePhase.installFailed => t(
          '下载并安装 $target',
          'Download and install $target',
        ),
        UpdatePhase.downloading => t(
          '正在准备安装包 ${controller.percent}%',
          'Preparing installer ${controller.percent}%',
        ),
        UpdatePhase.checking => t('正在检查…', 'Checking…'),
        _ => t('检查更新', 'Check for updates'),
      };
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          OutlinedButton.icon(
            onPressed: version == null || controller.busy
                ? null
                : () => controller.run(version!),
            icon: const Icon(Icons.system_update_alt_rounded, size: 18),
            label: Text(action),
          ),
          if (status != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Semantics(liveRegion: true, child: Text(status)),
            ),
        ],
      );
    },
  );
}
