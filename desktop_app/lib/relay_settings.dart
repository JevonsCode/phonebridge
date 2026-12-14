import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'backend.dart';
import 'design.dart';

class RelaySettings extends StatefulWidget {
  const RelaySettings({
    super.key,
    required this.controller,
    required this.status,
    required this.t,
  });
  final DesktopController controller;
  final DesktopStatus status;
  final String Function(String, String) t;

  @override
  State<RelaySettings> createState() => _RelaySettingsState();
}

class _RelaySettingsState extends State<RelaySettings> {
  late final url = TextEditingController(text: widget.status.relayUrl);
  bool invalid = false;

  @override
  void didUpdateWidget(RelaySettings oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.status.relayUrl != widget.status.relayUrl) {
      url.text = widget.status.relayUrl ?? '';
      invalid = false;
    }
  }

  @override
  void dispose() {
    url.dispose();
    super.dispose();
  }

  void save() {
    final text = url.text.trim();
    final uri = Uri.tryParse(text);
    if (uri == null ||
        uri.host.isEmpty ||
        uri.host.split('.').any((part) => part.isEmpty) ||
        (uri.hasPort && (uri.port < 1 || uri.port > 65535)) ||
        !RegExp(
          r'^wss://[\p{L}\p{M}\p{N}.-]+(:[0-9]{1,5})?(/[a-zA-Z0-9_-]{1,64})?/?$',
          unicode: true,
        ).hasMatch(text)) {
      setState(() => invalid = true);
      return;
    }
    setState(() => invalid = false);
    widget.controller.mutate('relay', {'relayBaseUrl': text});
  }

  @override
  Widget build(BuildContext context) {
    final t = widget.t;
    final id = widget.status.relayRoomId;
    final enabled = widget.controller.ready && !widget.controller.mutating;
    final state = switch (widget.status.relayState) {
      'waiting' => t('等待手机连接', 'Waiting for phone'),
      'connecting' => t('正在连接', 'Connecting'),
      'connected' => t('已连接中继', 'Connected via relay'),
      'denied' => t('请在中继端授权此房间 ID', 'Allow this room ID on the relay'),
      'invalid' => t('配置无效，请重新保存', 'Invalid settings. Save again.'),
      'route' => t('无此中继路径（404），请检查网关规则', 'Relay path not found (404)'),
      'redirect' => t(
        '地址发生跳转，请填写最终 WSS 地址',
        'Redirect blocked. Use the final WSS address.',
      ),
      'certificate' => t(
        '证书不受信任，请检查域名和证书链',
        'Certificate not trusted. Check the hostname and chain.',
      ),
      'unavailable' => t('暂时不可用，正在重试', 'Unavailable, retrying'),
      _ => t('未启用', 'Off'),
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 12,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              t('自建中继', 'Self-hosted relay'),
              style: Theme.of(context).textTheme.titleMedium,
            ),
            Text(state, style: const TextStyle(color: muted)),
          ],
        ),
        const SizedBox(height: 10),
        Text(
          t(
            'Wi-Fi 和移动网络都需能访问此 WSS 服务。保存后请在中继端授权房间 ID，再扫码配对。中继模式需要保持电脑应用运行，一次可连接一台手机，不支持文件传输。',
            'Use a trusted WSS endpoint reachable on Wi-Fi or mobile data. Save, allow the room ID on the relay, then scan the new QR. Keep this app running. Relay mode supports one phone and no file transfers.',
          ),
        ),
        const SizedBox(height: 14),
        TextField(
          key: const Key('relay-url'),
          controller: url,
          enabled: enabled,
          autocorrect: false,
          enableSuggestions: false,
          keyboardType: TextInputType.url,
          maxLength: 512,
          onSubmitted: (_) => save(),
          decoration: InputDecoration(
            border: const OutlineInputBorder(),
            counterText: '',
            labelText: t('中继地址', 'Relay URL'),
            hintText: 'wss://relay.example/phonebridge',
            errorMaxLines: 2,
            errorText: invalid
                ? t(
                    '请输入 WSS 地址，可包含一段路径。',
                    'Enter a WSS URL with at most one path segment.',
                  )
                : null,
          ),
        ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 10,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            FilledButton(
              key: const Key('relay-save'),
              onPressed: enabled ? save : null,
              child: Text(t('保存中继', 'Save relay')),
            ),
            if (id != null)
              TextButton.icon(
                key: const Key('relay-copy-room'),
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: id));
                  if (context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content: Text(t('已复制房间 ID', 'Room ID copied'))),
                    );
                  }
                },
                icon: const Icon(Icons.copy_rounded, size: 16),
                label: Text(t('复制房间 ID', 'Copy room ID')),
              ),
            if (widget.status.relayState != 'off')
              TextButton(
                key: const Key('relay-off'),
                onPressed: enabled
                    ? () => widget.controller.mutate('relay', {
                        'relayBaseUrl': '',
                      })
                    : null,
                child: Text(t('关闭中继', 'Disable relay')),
              ),
          ],
        ),
      ],
    );
  }
}
