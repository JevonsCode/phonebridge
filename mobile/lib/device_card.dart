import 'package:flutter/material.dart';
import 'app_language.dart';
import 'automation_settings.dart';
import 'design.dart';

// Same one-segment prefix as EndpointPolicy. A direct WSS pairing is still LAN.
bool isRelayEndpoint(String? endpoint) {
  final uri = Uri.tryParse(endpoint ?? '');
  return uri?.scheme == 'wss' &&
      RegExp(r'^/[a-zA-Z0-9_-]{1,64}/device$').hasMatch(uri!.path);
}

class ConnectionBadge extends StatelessWidget {
  const ConnectionBadge({
    super.key,
    required this.endpoint,
    this.usb = false,
    this.tailnet = false,
  });
  final String? endpoint;
  final bool usb, tailnet;

  @override
  Widget build(BuildContext context) {
    final (icon, label, color) = usb
        ? (Icons.usb_rounded, 'USB', muted)
        : tailnet
        ? (Icons.hub_outlined, 'Tailscale', muted)
        : isRelayEndpoint(endpoint)
        ? (Icons.cloud_outlined, tr(context, '中继'), const Color(0xFF067060))
        : (Icons.lan_outlined, tr(context, '局域网'), blue);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: color.withValues(alpha: .09),
        borderRadius: BorderRadius.circular(7),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 15, color: color),
            const SizedBox(width: 4),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: color,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Details occupy their own row so card actions always line up.
class DeviceGrid extends StatelessWidget {
  const DeviceGrid({super.key, required this.cards});
  final List<DeviceCard> cards;
  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      const gap = 12.0;
      final minWidth = 148 * MediaQuery.textScalerOf(context).scale(14) / 14;
      final columns = ((box.maxWidth + gap) / (minWidth + gap)).floor().clamp(
        1,
        5,
      );
      final width = (box.maxWidth - (columns - 1) * gap) / columns;
      return Wrap(
        spacing: gap,
        runSpacing: gap,
        children: [
          for (var i = 0; i < cards.length; i += columns) ...[
            for (final card in cards.skip(i).take(columns))
              SizedBox(width: width, child: card),
            for (final card
                in cards.skip(i).take(columns).where((c) => c.expanded))
              SizedBox(width: box.maxWidth, child: card.details(context)),
          ],
        ],
      );
    },
  );
}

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
    final name = computer['name'] as String? ?? '';
    final endpoint = computer['endpoint'] as String?;
    final relay = isRelayEndpoint(endpoint);
    final error = (computer['lastError'] as String? ?? '').isNotEmpty;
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
          color: expanded
              ? blue
              : rank >= 2
              ? const Color(0xFFE0E3E8)
              : relay
              ? const Color(0xFFBDDFD8)
              : const Color(0xFFC7DCED),
        ),
      ),
      color: rank >= 2
          ? const Color(0xFFF8F9FB)
          : relay
          ? const Color(0xFFF1FAF7)
          : const Color(0xFFF0F6FC),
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
                      if (error)
                        Tooltip(
                          message: tr(context, '连接异常，请检查电脑服务或网络'),
                          child: const Icon(
                            Icons.error_outline_rounded,
                            size: 18,
                            color: Color(0xFFB13B31),
                          ),
                        ),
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
                  Tooltip(
                    message: name,
                    child: Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    [
                      if (system.isNotEmpty)
                        system == 'Other' ? tr(context, '其他系统') : system,
                      tr(context, state),
                    ].join(' · '),
                    key: Key('computer-system-$id'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: rank < 2 ? blue : muted,
                    ),
                  ),
                  const SizedBox(height: 8),
                  ConnectionBadge(
                    key: Key('computer-route-$id'),
                    endpoint: endpoint,
                    usb: computer['viaUsb'] == true,
                    tailnet: computer['viaTailnet'] == true,
                  ),
                  const SizedBox(height: 4),
                ],
              ),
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

  Widget details(BuildContext context) {
    final id = computer['id'];
    final resumable = computer['resumeAllowed'] == true;
    final resumeButton = TextButton(
      key: Key('resume-$id'),
      onPressed: onResume,
      child: Text(tr(context, resumable ? '暂停连接' : '恢复连接')),
    );

    return Material(
      color: const Color(0xFFF6F8FC),
      borderRadius: BorderRadius.circular(16),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 12),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                computer['name'] as String? ?? '',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              Text(
                computer['endpoint'] as String? ?? '',
                style: const TextStyle(fontSize: 12, color: muted),
              ),
              if (resumable)
                ProtectedControl(name: 'computer-resume', child: resumeButton)
              else
                resumeButton,
              if (isRelayEndpoint(computer['endpoint'] as String?))
                Text(
                  tr(context, '中继需在电脑端启动'),
                  style: const TextStyle(color: muted, fontSize: 13),
                )
              else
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
      ),
    );
  }
}
