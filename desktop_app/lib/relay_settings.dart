import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'backend.dart';
import 'design.dart';
import 'cloud_relay.dart';

class RelaySettings extends StatefulWidget {
  const RelaySettings({
    super.key,
    required this.controller,
    required this.status,
    required this.t,
    this.presetUrl = const String.fromEnvironment(
      'PHONEBRIDGE_DEFAULT_RELAY_URL',
    ),
  });

  final String presetUrl;
  final DesktopController controller;
  final DesktopStatus status;
  final String Function(String, String) t;

  @override
  State<RelaySettings> createState() => _RelaySettingsState();
}

class _RelaySettingsState extends State<RelaySettings> {
  // A private build may suggest a relay. Only an explicit save starts a connection.
  bool get hasPreset =>
      widget.presetUrl.isNotEmpty && validUrl(widget.presetUrl);

  String get initialUrl => widget.status.relayState == 'off' && hasPreset
      ? widget.presetUrl
      : widget.status.relayUrl ?? '';

  late final url = TextEditingController(text: initialUrl);
  bool invalid = false;

  @override
  void didUpdateWidget(RelaySettings oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.status.relayUrl != widget.status.relayUrl ||
        oldWidget.presetUrl != widget.presetUrl) {
      url.text = initialUrl;
      invalid = false;
    }
  }

  @override
  void dispose() {
    url.dispose();
    super.dispose();
  }

  static bool validUrl(String text) {
    final uri = Uri.tryParse(text);
    return text.length <= 512 &&
        uri != null &&
        uri.host.isNotEmpty &&
        uri.host.split('.').every((part) => part.isNotEmpty) &&
        (!uri.hasPort || (uri.port >= 1 && uri.port <= 65535)) &&
        RegExp(
          r'^wss://[\p{L}\p{M}\p{N}.-]+(:[0-9]{1,5})?(/[a-zA-Z0-9_-]{1,64})?/?$',
          unicode: true,
        ).hasMatch(text);
  }

  void save() {
    final text = url.text.trim();
    if (!validUrl(text)) {
      setState(() => invalid = true);
      return;
    }
    setState(() => invalid = false);
    saveAddress(text);
  }

  Future<void> deleteRelay() async {
    final primary = widget.status.relayRoomId;
    if (primary == null) return;
    final confirmed = await confirmRelayChange(
      context,
      widget.t,
      widget.t(
        '删除会清除这台电脑上的所有中继房间和配对，重新连接需要再次扫码。云端中继和邀请会保留。如需暂时断开，请使用「暂停中继」。',
        'This removes all relay rooms and pairings from this computer. Pairing again requires a new scan. The hosted relay and invites stay active. To disconnect temporarily, pause instead.',
      ),
      deleting: true,
    );
    if (!mounted || !confirmed) return;
    await widget.controller.mutate('relay', {
      'action': 'delete',
      'roomId': primary,
    });
  }

  Future<void> saveAddress(String value) async {
    if (widget.status.relayState == 'off' &&
        RegExp(
          r'^wss://pb-[a-f0-9]{20}\.[a-z0-9-]{1,63}\.workers\.dev/phonebridge$',
        ).hasMatch(value)) {
      try {
        await widget.controller.relayCloud('restore', {'address': value});
      } catch (_) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                widget.t(
                  '无法恢复管理，请核对地址和电脑身份。受邀用户请使用邀请码。',
                  'Cannot restore this relay. Check the address and desktop identity. Guests should use an invite.',
                ),
              ),
            ),
          );
        }
      }
      return;
    } else if (widget.status.relayRoomId != null &&
        value != widget.status.relayUrl) {
      if (!await confirmRelayChange(
        context,
        widget.t,
        widget.t(
          '更换地址会删除本机所有中继房间和配对，需要重新扫码。',
          'Changing the address removes all local relay rooms and requires pairing again.',
        ),
      )) {
        return;
      }
    }
    if (mounted) {
      await widget.controller.mutate('relay', {'relayBaseUrl': value});
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = widget.t;
    final id = widget.status.pairingRoom?.id ?? widget.status.relayRoomId;
    final enabled = widget.controller.ready && !widget.controller.mutating;
    final role = widget.status.cloudRole;
    final off = widget.status.relayState == 'off';
    final paused = widget.status.relayState == 'paused';
    final custom =
        !off &&
        role == null &&
        RegExp(
          r'^wss://[a-z0-9.-]+\.[a-z]{2,63}/phonebridge$',
        ).hasMatch(widget.status.relayUrl ?? '');
    final state = roomState(widget.status.relayState, t);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 12,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              hasPreset || off || role != null
                  ? t('中继连接', 'Relay connection')
                  : t('自建中继', 'Self-hosted relay'),
              style: Theme.of(context).textTheme.titleMedium,
            ),
            if (role == 'owner' || custom)
              CloudRelay(
                controller: widget.controller,
                role: custom ? 'custom' : role,
                t: t,
              ),
            if (paused || widget.status.relayRooms.isEmpty)
              Text(state, style: const TextStyle(color: muted)),
          ],
        ),
        const SizedBox(height: 10),
        if (off) CloudRelay(controller: widget.controller, role: null, t: t),
        if (off)
          Text(
            t('或手动配置自建中继', 'Or enter a self-hosted relay'),
            style: const TextStyle(color: muted),
          )
        else if (paused)
          Text(
            t(
              '所有中继房间已暂停，原有配对已保留。启用后，已配对的手机无需重新扫码。',
              'All rooms are paused. Your paired phones can reconnect without scanning again.',
            ),
          )
        else if (role != null)
          Text(
            role == 'owner'
                ? t(
                    '已部署到你的 Cloudflare 账号。请保持电脑应用运行，使用自己的手机扫码。',
                    'Hosted in your Cloudflare account. Keep this app open and scan with your phone.',
                  )
                : t(
                    '已通过邀请加入。请在自己的电脑和手机之间扫码配对。',
                    'Joined by invitation. Pair your own computer and phone.',
                  ),
          )
        else
          Text(
            t(
              '每台手机使用独立房间。先在中继端授权房间 ID，再让对应手机扫码。请保持电脑应用运行。新版安卓端可接收最大 1 GiB 的文件。',
              'Use one room per phone. Allow each room ID on the relay, then scan its QR. Keep this app running. Updated Android phones can receive files up to 1 GiB.',
            ),
          ),
        const SizedBox(height: 14),
        if (role != null || paused)
          SelectableText(
            widget.status.relayUrl!,
            style: const TextStyle(color: muted),
          )
        else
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
        if (paused && widget.status.relayRooms.isNotEmpty) ...[
          const SizedBox(height: 8),
          Text(
            widget.status.relayRooms
                .asMap()
                .entries
                .map(
                  (entry) => entry.value.name.isNotEmpty
                      ? entry.value.name
                      : t('房间 ${entry.key + 1}', 'Room ${entry.key + 1}'),
                )
                .join(' · '),
          ),
        ],
        if (!paused && widget.status.pairingRoom != null) ...[
          const SizedBox(height: 16),
          RoomPicker(
            controller: widget.controller,
            status: widget.status,
            t: t,
          ),
        ],
        const SizedBox(height: 12),
        Wrap(
          spacing: 10,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            if (role == null && !paused)
              FilledButton.tonal(
                key: const Key('relay-save'),
                onPressed: enabled ? save : null,
                child: Text(
                  widget.status.relayState == 'off' && hasPreset
                      ? t('启用中继', 'Enable relay')
                      : t('保存中继', 'Save relay'),
                ),
              ),
            if (!paused && id != null && widget.status.pairingRoom == null)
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
            if (widget.status.relayRoomId != null) ...[
              FilledButton.tonalIcon(
                key: Key(paused ? 'relay-resume' : 'relay-pause'),
                onPressed: enabled
                    ? () => widget.controller.mutate('relay', {
                        'action': paused ? 'resume' : 'pause',
                      })
                    : null,
                icon: Icon(
                  paused ? Icons.play_arrow_rounded : Icons.pause_rounded,
                ),
                label: Text(
                  paused ? t('启用中继', 'Enable relay') : t('暂停中继', 'Pause relay'),
                ),
              ),
              TextButton(
                key: const Key('relay-delete'),
                style: TextButton.styleFrom(
                  foregroundColor: Theme.of(context).colorScheme.error,
                ),
                onPressed: enabled ? deleteRelay : null,
                child: Text(t('删除中继', 'Delete relay')),
              ),
            ],
          ],
        ),
      ],
    );
  }
}

String roomState(String? value, String Function(String, String) t) =>
    switch (value) {
      'wrong-device' => t(
        '手机与房间不匹配，请核对配对码',
        'Phone belongs to a different room',
      ),
      'storage' => t('无法保存手机绑定', 'Could not save phone binding'),
      'paused' => t('已暂停', 'Paused'),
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

Future<bool> confirmRelayChange(
  BuildContext context,
  String Function(String, String) t,
  String message, {
  bool deleting = false,
}) async =>
    await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(
          deleting
              ? t('删除本机中继？', 'Delete local relay?')
              : t('更改中继', 'Change relay'),
        ),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: Text(t('取消', 'Cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            style: deleting
                ? FilledButton.styleFrom(
                    backgroundColor: Theme.of(dialog).colorScheme.error,
                  )
                : null,
            child: Text(
              deleting ? t('确认删除', 'Confirm deletion') : t('继续', 'Continue'),
            ),
          ),
        ],
      ),
    ) ??
    false;

class RoomPicker extends StatelessWidget {
  const RoomPicker({
    super.key,
    required this.controller,
    required this.status,
    required this.t,
  });
  final DesktopController controller;
  final DesktopStatus status;
  final String Function(String, String) t;

  String name(RelayRoom room) {
    if (room.name.isNotEmpty) return room.name;
    final phone = status.devices
        .where((d) => d.id == room.deviceId)
        .firstOrNull;
    return phone?.displayName ?? t('主房间', 'Primary room');
  }

  Future<void> add(BuildContext context) async {
    String value = '';
    final form = GlobalKey<FormState>();
    final result = await showDialog<String>(
      context: context,
      builder: (dialog) {
        void submit() {
          if (form.currentState!.validate()) {
            Navigator.pop(dialog, value.trim());
          }
        }

        return AlertDialog(
          title: Text(t('添加中继房间', 'Add relay room')),
          content: Form(
            key: form,
            child: TextFormField(
              key: const Key('relay-room-name'),
              autofocus: true,
              maxLength: 48,
              onChanged: (v) => value = v,
              onFieldSubmitted: (_) => submit(),
              decoration: InputDecoration(
                labelText: t('房间名称', 'Room name'),
                helperText: t(
                  '每台手机需要独立的房间 ID',
                  'Each phone needs its own room ID.',
                ),
                helperMaxLines: 2,
              ),
              validator: (v) =>
                  v == null ||
                      v.trim().isEmpty ||
                      status.relayRooms.any((r) => name(r) == v.trim())
                  ? t('请输入未使用的名称', 'Enter a unique name')
                  : null,
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog),
              child: Text(t('取消', 'Cancel')),
            ),
            FilledButton(
              key: const Key('relay-room-create'),
              onPressed: submit,
              child: Text(t('添加', 'Add')),
            ),
          ],
        );
      },
    );
    if (result != null && context.mounted) {
      await controller.mutate('relay', {'action': 'add', 'name': result});
    }
  }

  @override
  Widget build(BuildContext context) {
    final selected = status.pairingRoom!;
    final enabled = controller.ready && !controller.mutating;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: DropdownButtonFormField<String>(
                key: ValueKey('relay-picker-${selected.id}'),
                decoration: InputDecoration(
                  labelText: t('配对房间', 'Pairing room'),
                  border: const OutlineInputBorder(),
                  isDense: true,
                ),
                isExpanded: true,
                initialValue: selected.id,
                items: [
                  for (final room in status.relayRooms)
                    DropdownMenuItem(
                      value: room.id,
                      child: Text(
                        name(room),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
                onChanged: enabled
                    ? (id) {
                        if (id != null && id != selected.id) {
                          controller.mutate('relay', {
                            'action': 'pair',
                            'roomId': id,
                          });
                        }
                      }
                    : null,
              ),
            ),
            if (status.cloudRole != 'guest')
              IconButton(
                key: const Key('relay-room-add'),
                tooltip: t('添加中继房间', 'Add relay room'),
                onPressed: enabled ? () => add(context) : null,
                icon: const Icon(Icons.add_rounded),
              ),
            if (selected.id != status.relayRoomId)
              IconButton(
                key: const Key('relay-room-remove'),
                tooltip: t('删除此房间', 'Remove this room'),
                onPressed: enabled
                    ? () async {
                        if (await confirmRelayChange(
                              context,
                              t,
                              t(
                                '仅断开并删除「${name(selected)}」。其他房间保持连接。',
                                'Remove only “${name(selected)}”. Other rooms stay connected.',
                              ),
                            ) &&
                            context.mounted) {
                          await controller.mutate('relay', {
                            'action': 'remove',
                            'roomId': selected.id,
                          });
                        }
                      }
                    : null,
                icon: const Icon(Icons.delete_outline_rounded, size: 20),
              ),
          ],
        ),
        const SizedBox(height: 6),
        Text(
          status.cloudRole == 'guest' && selected.state == 'denied'
              ? t('邀请已失效，请使用新邀请码。', 'Access ended. Use a new invite.')
              : roomState(selected.state, t),
          style: const TextStyle(color: muted, fontSize: 13),
        ),
        if (status.cloudRole == null)
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              key: const Key('relay-copy-selected-room'),
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: selected.id));
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text(t('已复制房间 ID', 'Room ID copied'))),
                  );
                }
              },
              icon: const Icon(Icons.copy_rounded, size: 16),
              label: Text(t('复制房间 ID', 'Copy room ID')),
            ),
          ),
      ],
    );
  }
}
