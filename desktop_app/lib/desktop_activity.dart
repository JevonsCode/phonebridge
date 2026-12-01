import 'dart:io';

import 'package:flutter/material.dart';
import 'backend.dart';
import 'design.dart';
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

const _methods = {
  'tap': ('点击', 'Tap'),
  'swipe': ('滑动', 'Swipe'),
  'long_press': ('长按', 'Long press'),
  'state': ('读取界面', 'Read screen'),
  'screenshot': ('截图', 'Screenshot'),
  'set_text': ('设置文本', 'Set text'),
  'commit_text': ('输入文本', 'Enter text'),
  'global_action': ('系统导航', 'System navigation'),
  'launch_app': ('打开应用', 'Open app'),
  'get_clipboard': ('读取剪贴板', 'Read clipboard'),
  'set_clipboard': ('写入剪贴板', 'Write clipboard'),
  'node_action': ('操作界面元素', 'Element action'),
  'file_offer': ('发送文件', 'Send file'),
  'acquire_control': ('请求控制', 'Request control'),
  'release_control': ('释放控制', 'Release control'),
  'control_status': ('查看控制状态', 'Read control status'),
  'renew_control': ('延长控制时间', 'Renew control'),
};

const _events = {
  'queued': ('已加入控制队列', 'Queued for control'),
  'active': ('已取得控制', 'Control granted'),
  'released': ('已释放控制', 'Control released'),
  'expired': ('控制已过期', 'Control expired'),
  'cancelled': ('控制已取消', 'Control cancelled'),
};

const _states = {
  'started': ('已发起，结果待确认', 'Started, outcome pending'),
  'completed': ('成功', 'Succeeded'),
  'failed': ('失败', 'Failed'),
  'uncertain': ('结果未知', 'Outcome unknown'),
};

class CallHistory extends StatefulWidget {
  const CallHistory({required this.controller, required this.t, super.key});
  final DesktopController controller;
  final Translate t;

  @override
  State<CallHistory> createState() => _CallHistoryState();
}

class _CallHistoryState extends State<CallHistory> {
  List<Map<String, dynamic>> rows = const [];
  bool loading = false, failed = false;

  Future<void> refresh() async {
    if (loading) return;
    setState(() {
      loading = true;
      failed = false;
    });
    try {
      final next = await widget.controller.readOperations();
      if (mounted) setState(() => rows = next);
    } catch (_) {
      if (mounted) setState(() => failed = true);
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  Widget row(Map<String, dynamic> item, Map<String, String> names) {
    final t = widget.t;
    final method = _events[item['controlEvent']] ?? _methods[item['method']];
    final state = _states[item['status']];
    final time = DateTime.parse(item['time']).toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    final timestamp =
        '${time.year}-${two(time.month)}-${two(time.day)} ${two(time.hour)}:${two(time.minute)}:${two(time.second)}';
    final id = item['deviceId'];
    final result = state == null ? item['status'] : t(state.$1, state.$2);
    final device = names[id] ?? id ?? t('未指定手机', 'No phone selected');
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '${method == null ? item['method'] : t(method.$1, method.$2)} · $result',
            style: TextStyle(
              fontWeight: FontWeight.w600,
              color: item['status'] == 'failed'
                  ? Theme.of(context).colorScheme.error
                  : ink,
            ),
          ),
          Text(
            [
              timestamp,
              device,
              if (item['durationMs'] != null) '${item['durationMs']} ms',
              if (item['errorCode'] != null) item['errorCode'],
            ].join(' · '),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = widget.t;
    final names = {
      for (final phone
          in widget.controller.status?.devices ?? <DesktopDevice>[])
        phone.id: phone.displayName,
    };
    return ExpansionTile(
      tilePadding: EdgeInsets.zero,
      childrenPadding: EdgeInsets.zero,
      expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
      leading: const Icon(Icons.history_rounded),
      title: Text(t('调用记录', 'Call history')),
      onExpansionChanged: (open) {
        if (open) refresh();
      },
      children: [
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 12,
          children: [
            Text(t('最近 50 条 · 按时间倒序', 'Latest 50 calls · Newest first')),
            TextButton.icon(
              onPressed: loading ? null : refresh,
              icon: const Icon(Icons.refresh, size: 18),
              label: Text(t('刷新', 'Refresh')),
            ),
          ],
        ),
        if (loading) const LinearProgressIndicator(),
        if (failed)
          Text(
            t(
              '无法读取调用记录，请确认桌面服务已启动，再点刷新。',
              'Could not read call history. Start the desktop service and refresh.',
            ),
          ),
        if (!failed && !loading && rows.isEmpty)
          Text(t('暂无调用记录', 'No calls recorded yet.')),
        for (final entry in rows) ...[const Divider(), row(entry, names)],
      ],
    );
  }
}
