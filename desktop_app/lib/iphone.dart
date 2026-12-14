import 'package:flutter/material.dart';
import 'backend.dart';
import 'design.dart';

class IPhonePanel extends StatefulWidget {
  const IPhonePanel({
    super.key,
    required this.controller,
    required this.status,
    required this.t,
  });
  final DesktopController controller;
  final Map<String, dynamic> status;
  final String Function(String, String) t;

  @override
  State<IPhonePanel> createState() => _IPhonePanelState();
}

class _IPhonePanelState extends State<IPhonePanel> {
  final team = TextEditingController();
  final bundle = TextEditingController();
  String? selection;
  bool allowActions = false, useRelay = false, cellular = false;

  @override
  void dispose() {
    team.dispose();
    bundle.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(IPhonePanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.status['deviceId'] != widget.status['deviceId'] ||
        oldWidget.status['relayRoomId'] != widget.status['relayRoomId']) {
      allowActions = false;
      useRelay = false;
      cellular = false;
    }
  }

  String explain(String state, bool found) {
    final t = widget.t;
    return switch (state) {
      'scanning' => t(
        '正在通过 Xcode 查找真机…',
        'Looking for physical devices in Xcode…',
      ),
      'starting' => t(
        '正在签名并启动测试程序，请保持设备解锁。',
        'Signing and starting the test runner. Keep the device unlocked.',
      ),
      'waiting' => t(
        '正在等待设备建立加密连接。',
        'Waiting for the encrypted device connection.',
      ),
      'reconnecting' => t(
        '网络中断，正在尝试恢复连接（最长 45 秒）。恢复后请重新获取控制权并查看屏幕。',
        'Reconnecting for up to 45 seconds. Reacquire control and check the screen after recovery.',
      ),
      'connected' => t(
        '已连接。请让所选 App 保持在前台。',
        'Connected. Keep the selected app in the foreground.',
      ),
      'signing' => t(
        '签名不可用。请在 Xcode 核对开发团队、证书和描述文件。',
        'Check the development team, certificate and provisioning profile in Xcode.',
      ),
      'pairing' => t(
        '请解锁设备，在 Xcode 完成配对后重新查找。',
        'Unlock and pair the device with Xcode, then scan again.',
      ),
      'developer' => t(
        '需要在设备上开启开发者模式。',
        'Developer Mode is required on the device.',
      ),
      'xcode' => t(
        '未能运行 Xcode。请检查安装和命令行工具。',
        'Check Xcode and its command-line tools.',
      ),
      'relay' => t(
        '中继不可用。请核对 iOS 房间和证书。',
        'Check the relay certificate and iOS room.',
      ),
      'network' || 'timeout' => t(
        '未收到设备响应。请检查所选网络、中继和 Xcode 连接。',
        'No response. Check the network, relay and Xcode connection.',
      ),
      'hub' => t(
        '电脑服务不可用或设备已断开。',
        'The desktop service is unavailable or the device disconnected.',
      ),
      'paused' => t(
        '设备已暂停，请先在设备列表恢复连接。',
        'Resume this device in the device list.',
      ),
      'expired' => t('一小时会话已结束。', 'The one-hour session ended.'),
      'disconnected' => t(
        '连接已断开。未重发操作，请重连后先核对界面。',
        'Disconnected. No actions were replayed. Check the screen after reconnecting.',
      ),
      'runner' || 'protocol' => t(
        '测试程序未能运行。请在 Xcode 查看设备与签名状态。',
        'Check device readiness and signing in Xcode.',
      ),
      'scanned' when !found => t(
        '未找到 iPhone 或 iPad。请解锁设备，确认 Xcode 已配对且设备可用。',
        'Unlock the device and check that it is paired and available in Xcode.',
      ),
      _ => t(
        'Xcode 需保持连接。可通过 Wi-Fi 或中继测试一个指定 App。',
        'Keep Xcode connected to test one app over Wi-Fi or a relay.',
      ),
    };
  }

  @override
  Widget build(BuildContext context) {
    final t = widget.t;
    final data = widget.status;
    final state = data['state'] as String? ?? 'idle';
    final active = data['deviceId'] != null;
    final phones = (data['phones'] as List? ?? []).whereType<Map>().toList();
    final id = phones.any((p) => p['id'] == selection)
        ? selection
        : phones.length == 1
        ? phones.first['id'] as String
        : null;
    final phone = phones.where((p) => p['id'] == id).firstOrNull;
    final enabled = widget.controller.ready && !widget.controller.mutating;
    final room = data['relayRoomId'] as String?;
    final signTeam = team.text.trim().toUpperCase(),
        target = bundle.text.trim();
    final valid =
        phone?['paired'] == true &&
        phone?['developerMode'] != 'disabled' &&
        RegExp(r'^[A-Z0-9]{10}$').hasMatch(signTeam) &&
        target.length <= 200 &&
        RegExp(
          r'^[A-Za-z0-9][A-Za-z0-9-]*(\.[A-Za-z0-9][A-Za-z0-9-]*)+$',
        ).hasMatch(target);
    void send(String action, [Map<String, dynamic> fields = const {}]) {
      if (action == 'scan') {
        setState(() {
          allowActions = false;
        });
      }
      widget.controller.mutate('iphone', {'action': action, ...fields});
    }

    return Column(
      key: const Key('iphone-panel'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            const Icon(Icons.phone_iphone_rounded, color: blue, size: 22),
            const SizedBox(width: 10),
            const Expanded(
              child: Text(
                'iPhone / iPad',
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
              ),
            ),
            OutlinedButton(
              key: Key(active ? 'iphone-stop' : 'iphone-scan'),
              onPressed: !enabled ? null : () => send(active ? 'stop' : 'scan'),
              child: Text(active ? t('停止', 'Stop') : t('查找设备', 'Find devices')),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Text(
          explain(state, phones.isNotEmpty),
          style: const TextStyle(color: muted, fontSize: 13),
        ),
        if (active) ...[
          const SizedBox(height: 10),
          Text(
            [
              data['bundle'],
              data['actions'] == true
                  ? t('可操作', 'Actions enabled')
                  : t('只读', 'Read only'),
              if (data['cellular'] == true)
                t('移动数据中继', 'Cellular relay')
              else if (data['viaRelay'] == true)
                t('中继', 'Relay')
              else
                t('Wi-Fi 直连', 'Direct Wi-Fi'),
            ].join('  ·  '),
          ),
        ] else if (phones.isNotEmpty) ...[
          const SizedBox(height: 20),
          DropdownButtonFormField<String>(
            key: ValueKey('iphone-device-$id'),
            initialValue: id,
            isExpanded: true,
            hint: Text(t('选择已配对的设备', 'Select a paired device')),
            items: phones
                .map(
                  (p) => DropdownMenuItem<String>(
                    value: p['id'] as String,
                    child: Text(
                      [
                        p['label'],
                        switch (p['transport']) {
                          'usb' => 'USB',
                          'wifi' => 'Wi-Fi',
                          _ => 'Xcode',
                        },
                      ].join('  ·  '),
                    ),
                  ),
                )
                .toList(),
            onChanged: !enabled
                ? null
                : (v) => setState(() {
                    selection = v;
                    cellular = false;
                    allowActions = false;
                  }),
          ),
          if (phone != null &&
              (phone['paired'] != true ||
                  phone['developerMode'] == 'disabled')) ...[
            const SizedBox(height: 8),
            Text(
              explain(phone['paired'] != true ? 'pairing' : 'developer', true),
            ),
          ],
          const SizedBox(height: 14),
          TextField(
            key: const Key('iphone-team'),
            controller: team,
            enabled: enabled,
            decoration: InputDecoration(
              labelText: t('Apple 开发团队 ID', 'Apple Team ID'),
              hintText: t('10 位字母或数字', '10 letters or digits'),
            ),
            onChanged: (_) => setState(() {
              allowActions = false;
            }),
          ),
          const SizedBox(height: 12),
          TextField(
            key: const Key('iphone-bundle'),
            controller: bundle,
            enabled: enabled,
            autocorrect: false,
            decoration: InputDecoration(
              labelText: t('目标 App 的 Bundle ID', 'Target app bundle ID'),
              hintText: 'com.apple.mobilesafari',
            ),
            onChanged: (_) => setState(() {
              allowActions = false;
            }),
          ),
          const SizedBox(height: 10),
          if (room != null) ...[
            SwitchListTile.adaptive(
              contentPadding: EdgeInsets.zero,
              title: Text(t('使用已配置的中继', 'Use configured relay')),
              value: useRelay,
              onChanged: enabled
                  ? (v) => setState(() {
                      useRelay = v;
                      cellular = false;
                      allowActions = false;
                    })
                  : null,
            ),
            if (useRelay) ...[
              SwitchListTile.adaptive(
                key: const Key('iphone-cellular'),
                contentPadding: EdgeInsets.zero,
                title: Text(t('中继仅用移动数据', 'Use cellular only for the relay')),
                subtitle: Text(
                  t(
                    '关闭时由系统选择 Wi-Fi 或移动数据。可能产生流量费用。测试期间需保持 Xcode 连接。',
                    'Off uses the system network, including mobile data. Data charges may apply. Keep Xcode connected throughout the test.',
                  ),
                ),
                value: cellular,
                onChanged: enabled
                    ? (v) => setState(() {
                        cellular = v;
                        allowActions = false;
                      })
                    : null,
              ),
              SelectableText(
                'iOS Room ID  ·  $room',
                style: const TextStyle(fontSize: 12, color: muted),
              ),
            ],
          ],
          SwitchListTile.adaptive(
            key: const Key('iphone-actions'),
            contentPadding: EdgeInsets.zero,
            title: Text(t('允许本次操作', 'Allow actions this session')),
            subtitle: Text(
              t(
                '默认只读。会话最多持续一小时，可随时停止。',
                'Read-only by default. Stop anytime. One-hour limit.',
              ),
            ),
            value: allowActions,
            onChanged: enabled && valid
                ? (v) => setState(() => allowActions = v)
                : null,
          ),
          const SizedBox(height: 12),
          Align(
            alignment: Alignment.centerRight,
            child: FilledButton.icon(
              key: const Key('iphone-start'),
              icon: Icon(
                useRelay ? Icons.cloud_outlined : Icons.wifi_rounded,
                size: 18,
              ),
              onPressed: !enabled || !valid
                  ? null
                  : () => send('start', {
                      'id': id,
                      'team': signTeam,
                      'bundle': target,
                      'actions': allowActions,
                      'viaRelay': useRelay,
                      if (useRelay) 'roomId': room,
                      if (useRelay && cellular) 'cellular': true,
                    }),
              label: Text(
                allowActions
                    ? t('连接并允许操作', 'Connect with actions')
                    : t('只读连接', 'Connect read-only'),
              ),
            ),
          ),
        ],
      ],
    );
  }
}
