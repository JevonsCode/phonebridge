import 'package:flutter/material.dart';
import 'app_language.dart';
import 'automation_settings.dart';
import 'design.dart';

class DeviceCard extends StatelessWidget {
  const DeviceCard({
    super.key,
    required this.computer,
    required this.rank,
    required this.expanded,
    required this.onDetails,
    required this.onSelect,
    required this.onRename,
    required this.onForget,
    required this.onResume,
    required this.onStart,
    required this.onActions,
  });
  final Map<String, dynamic> computer;
  final int rank;
  final bool expanded;
  final VoidCallback onDetails;
  final VoidCallback? onSelect, onRename, onForget, onResume, onStart;
  final ValueChanged<bool>? onActions;

  @override
  Widget build(BuildContext context) {
    final id = computer['id'];
    final system = computer['systemName'] as String? ?? '';
    final resumable = computer['resumeAllowed'] == true;
    final resumeButton = TextButton(
      key: Key('resume-$id'),
      onPressed: onResume,
      child: Text(tr(context, resumable ? '暂停连接' : '恢复连接')),
    );
    final state = switch (rank) {
      0 => '正在控制',
      1 => '已连接',
      2 => '正在连接',
      _ => computer['state'] == 'paused' ? '连接已暂停' : '已记住',
    };
    return Material(
      key: ValueKey('computer-card-$id'),
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(
          color: rank < 2 ? const Color(0xFFC7DCED) : const Color(0xFFE0E3E8),
        ),
      ),
      color: rank < 2 ? const Color(0xFFF0F6FC) : const Color(0xFFF8F9FB),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            key: Key('computer-$id'),
            onTap: onSelect,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      ComputerDisplay(online: rank < 2, controlling: rank == 0),
                      const Spacer(),
                      if (computer['active'] == true)
                        Tooltip(
                          message: tr(context, '当前电脑'),
                          child: const Icon(
                            Icons.check_circle,
                            size: 18,
                            color: blue,
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(
                    computer['name'] as String? ?? '',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 3),
                  Text(
                    [
                      if (system.isNotEmpty)
                        system == 'Other' ? tr(context, '其他系统') : system,
                      tr(context, state),
                    ].join(' · '),
                    key: Key('computer-system-$id'),
                    style: TextStyle(
                      fontSize: 12,
                      color: rank < 2 ? blue : muted,
                    ),
                  ),
                  if ((computer['lastError'] as String? ?? '').isNotEmpty)
                    Text(
                      tr(context, '连接异常，请检查电脑服务或网络'),
                      style: const TextStyle(
                        fontSize: 12,
                        color: Color(0xFFB13B31),
                      ),
                    ),
                ],
              ),
            ),
          ),
          if (expanded)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    computer['endpoint'] as String? ?? '',
                    style: const TextStyle(fontSize: 12, color: muted),
                  ),
                  if (resumable)
                    ProtectedControl(
                      name: 'computer-resume',
                      child: resumeButton,
                    )
                  else
                    resumeButton,
                  TextButton(
                    key: Key('start-service-$id'),
                    onPressed: onStart,
                    child: Text(tr(context, '启动电脑服务')),
                  ),
                  ProtectedControl(
                    name: 'computer-actions',
                    child: SwitchListTile(
                      key: Key('actions-$id'),
                      contentPadding: EdgeInsets.zero,
                      title: Text(
                        tr(context, '允许操作'),
                        style: const TextStyle(fontSize: 14),
                      ),
                      value: computer['actionsEnabled'] == true,
                      onChanged: onActions,
                    ),
                  ),
                ],
              ),
            ),
          const Divider(height: 1, indent: 12, endIndent: 12),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
            child: Row(
              children: [
                Expanded(
                  child: IconButton(
                    key: Key('details-$id'),
                    tooltip: tr(context, '连接设置'),
                    icon: Icon(
                      expanded ? Icons.expand_less : Icons.tune,
                      size: 18,
                    ),
                    onPressed: onDetails,
                  ),
                ),
                Expanded(
                  child: IconButton(
                    key: Key('rename-$id'),
                    tooltip: tr(context, '修改名称'),
                    icon: const Icon(Icons.edit_outlined, size: 18),
                    onPressed: onRename,
                  ),
                ),
                Expanded(
                  child: IconButton(
                    key: Key('forget-$id'),
                    tooltip: tr(context, '删除电脑'),
                    icon: const Icon(Icons.delete_outline_rounded, size: 18),
                    color: const Color(0xFFB13B31),
                    onPressed: onForget,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
