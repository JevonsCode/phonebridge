import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'backend.dart';
import 'design.dart';

typedef RelayText = String Function(String, String);

class CloudRelay extends StatefulWidget {
  const CloudRelay({
    super.key,
    required this.controller,
    required this.role,
    required this.t,
  });
  final DesktopController controller;
  final String? role;
  final RelayText t;
  @override
  State<CloudRelay> createState() => _CloudRelayState();
}

class _CloudRelayState extends State<CloudRelay> {
  String? working;
  String? error;

  String message(Object failure) {
    final t = widget.t;
    final detail = failure is BackendFailure ? failure.detail : null;
    return switch (detail) {
      'cloud-runtime' => t(
        '内置 Cloudflare 工具无法启动，请安装最新版桌面端后重试。',
        'The bundled Cloudflare tool could not start. Reinstall the latest desktop app.',
      ),
      'cloud-login' => t(
        '未完成 Cloudflare 登录。请在浏览器中授权后重试。',
        'Cloudflare sign-in did not finish. Authorize in your browser and retry.',
      ),
      'cloud-account' => t(
        '请重新登录并选择可用账号。',
        'Sign in again and select an available account.',
      ),
      'cloud-permission' => t(
        '此账号未授权管理 Workers。',
        'This account lacks Workers permissions.',
      ),
      'cloud-api' || 'cloud-domain' => t(
        '部署未完成。请检查 Cloudflare 账号是否已验证并启用 Workers。',
        'Deployment incomplete. Check email verification and Workers access.',
      ),
      'cloud-active' => t(
        '这台电脑已配置中继，无法重复部署。',
        'This desktop already has a relay.',
      ),
      'invite-invalid' => t(
        '邀请码无效、已过期或已被使用。',
        'This invite is invalid, expired or already used.',
      ),
      'cloud-custom' => t(
        '此地址未启用访客中继或暂时不可用。请检查访客路径。原有配对仍然有效。',
        'Guest relay unavailable. Check the guest route. Existing pairings are unchanged.',
      ),
      'cloud-limit' => t(
        '已达到限制，请撤销闲置邀请或稍后再试。',
        'Limit reached. Revoke unused invites or try again later.',
      ),
      'cloud-owner' => t(
        '仅部署时使用的电脑身份可管理邀请。',
        'Use the original desktop identity to manage invites.',
      ),
      _ => t(
        '暂时无法访问中继。新地址可能需要几分钟才能生效。',
        'Relay unavailable. A new address can take a few minutes to activate.',
      ),
    };
  }

  Future<void> run(String label, Future<void> Function() task) async {
    if (working != null) return;
    setState(() {
      working = label;
      error = null;
    });
    try {
      await task();
    } catch (e) {
      if (mounted) setState(() => error = message(e));
    } finally {
      if (mounted) setState(() => working = null);
    }
  }

  Future<void> deploy() async {
    final t = widget.t;
    final controller = widget.controller;
    await run(t('请在浏览器中登录并授权…', 'Authorize in your browser…'), () async {
      final reply = await controller.relayCloud('login');
      final accounts = (reply['accounts'] as List).cast<Map>();
      String? account;
      if (mounted && accounts.length == 1) {
        account = accounts.single['id'];
      } else if (mounted) {
        account = await showDialog<String>(
          context: context,
          builder: (ctx) => SimpleDialog(
            title: Text(t('选择部署账号', 'Choose deployment account')),
            children: [
              for (final item in accounts)
                SimpleDialogOption(
                  onPressed: () => Navigator.pop(ctx, item['id']),
                  child: Text(item['name'] as String),
                ),
            ],
          ),
        );
      }
      if (!mounted || account == null) {
        await controller.relayCloud('cancel');
        return;
      }
      setState(() => working = t('正在创建中继…', 'Deploying relay…'));
      await controller.relayCloud('deploy', {'account': account});
    });
  }

  Future<void> join() async {
    final t = widget.t;
    var text = '';
    final code = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(t('使用邀请码', 'Use invite code')),
        content: SizedBox(
          width: 380,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                t(
                  '仅接受可信来源的邀请，每个邀请码绑定一个房间。',
                  'Only accept invites from people you trust. One room per code.',
                ),
              ),
              const SizedBox(height: 14),
              TextField(
                key: const Key('cloud-code'),
                autofocus: true,
                autocorrect: false,
                enableSuggestions: false,
                maxLength: 304,
                minLines: 2,
                maxLines: 4,
                decoration: InputDecoration(
                  labelText: t('邀请码', 'Invite code'),
                  counterText: '',
                  border: const OutlineInputBorder(),
                ),
                onChanged: (value) => text = value.trim(),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(t('取消', 'Cancel')),
          ),
          FilledButton(
            key: const Key('cloud-join-confirm'),
            onPressed: () => Navigator.pop(ctx, text),
            child: Text(t('加入中继', 'Join relay')),
          ),
        ],
      ),
    );
    if (!mounted || code == null) return;
    if (code.startsWith('PB2.')) {
      final host = RegExp(
        r'^PB2\.([a-z0-9.-]{3,253})\.[\w-]{43}$',
      ).firstMatch(code)?.group(1);
      if (host == null) {
        setState(() => error = t('邀请码无效', 'Invalid invite code'));
        return;
      }
      final trust = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(t('确认中继地址', 'Confirm relay address')),
          content: Text(
            t(
              '将使用独立房间。仅在你信任此域名时继续。\n\n$host',
              'You will use a separate room. Continue only if you trust this host.\n\n$host',
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(t('取消', 'Cancel')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(t('信任并加入', 'Trust and join')),
            ),
          ],
        ),
      );
      if (!mounted || trust != true) return;
    }
    await run(t('正在验证邀请…', 'Checking invite…'), () async {
      await widget.controller.relayCloud('join', {'code': code});
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = widget.t;
    final active =
        working == null &&
        widget.controller.ready &&
        !widget.controller.mutating;
    if (widget.role == 'owner' || widget.role == 'custom') {
      return TextButton.icon(
        key: const Key('cloud-invites'),
        icon: const Icon(Icons.person_add_alt_1_rounded, size: 18),
        onPressed: active
            ? () => showDialog<void>(
                context: context,
                builder: (_) => _Invitations(
                  controller: widget.controller,
                  t: t,
                  describe: message,
                  custom: widget.role == 'custom',
                ),
              )
            : null,
        label: Text(t('邀请与管理', 'Manage invites')),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          t(
            '在浏览器授权后，将自动在你的账号下创建 Worker 和独立中继。没有 workers.dev 子域名时将自动注册一个。',
            'After browser approval, PhoneBridge creates a Worker in your account and registers a workers.dev subdomain if needed.',
          ),
        ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 10,
          runSpacing: 6,
          children: [
            FilledButton.icon(
              key: const Key('cloud-deploy'),
              onPressed: active ? deploy : null,
              icon: const Icon(Icons.cloud_upload_outlined, size: 18),
              label: Text(t('部署到 Cloudflare', 'Deploy to Cloudflare')),
            ),
            OutlinedButton.icon(
              key: const Key('cloud-join'),
              onPressed: active ? join : null,
              icon: const Icon(Icons.key_rounded, size: 18),
              label: Text(t('使用邀请码', 'Use invite code')),
            ),
          ],
        ),
        if (working != null)
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Row(
              children: [
                const SizedBox.square(
                  dimension: 14,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(working!, style: const TextStyle(color: muted)),
                ),
              ],
            ),
          ),
        if (error != null)
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Text(
              error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ),
        const SizedBox(height: 18),
      ],
    );
  }
}

class _Invitations extends StatefulWidget {
  const _Invitations({
    required this.controller,
    required this.t,
    required this.describe,
    required this.custom,
  });
  final DesktopController controller;
  final RelayText t;
  final bool custom;
  final String Function(Object) describe;
  @override
  State<_Invitations> createState() => _InvitationsState();
}

class _InvitationsState extends State<_Invitations> {
  List<Map> items = [];
  String? code, codeId, error;
  bool busy = false;
  bool copied = false;
  @override
  void initState() {
    super.initState();
    update();
  }

  Future<void> update([String action = 'list', String? id]) async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    final call = widget.controller.relayCloud;
    try {
      if (action == 'invite') {
        final result = await call('invite');
        code = result['code'] as String;
        codeId = result['id'] as String;
        copied = false;
      } else if (action == 'revoke') {
        await call('revoke', {'id': id!});
        if (codeId == id) code = null;
      }
      items = ((await call('list'))['invites'] as List).cast<Map>();
      if (!items.any((e) => e['id'] == codeId && e['used'] == false)) {
        code = null;
      }
    } catch (e) {
      if (mounted) error = widget.describe(e);
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> revoke(String id) async {
    final t = widget.t;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(t('撤销邀请？', 'Revoke invite?')),
        content: Text(
          t(
            '对应的设备会立即断开，其他房间不受影响。',
            'The invited device will disconnect. Other rooms will stay online.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(t('取消', 'Cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(t('撤销', 'Revoke')),
          ),
        ],
      ),
    );
    if (ok == true && mounted) await update('revoke', id);
  }

  @override
  Widget build(BuildContext context) {
    final t = widget.t;
    return AlertDialog(
      title: Row(
        children: [
          Expanded(child: Text(t('中继邀请', 'Relay invites'))),
          IconButton(
            tooltip: t('刷新', 'Refresh'),
            onPressed: busy ? null : () => update(),
            icon: const Icon(Icons.refresh_rounded),
          ),
          IconButton(
            tooltip: t('关闭', 'Close'),
            onPressed: () => Navigator.pop(context),
            icon: const Icon(Icons.close_rounded),
          ),
        ],
      ),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                t(
                  '邀请码 24 小时内有效，只能兑换一次。对方在电脑端选择「使用邀请码」，再用自己的手机扫码。',
                  'Single-use codes expire in 24 hours. Recipients choose Use invite code on their computer, then scan their own QR.',
                ),
              ),
              if (widget.custom)
                Text(
                  t(
                    '自建中继邀请码需要桌面端 0.12.2 或更高版本。不会分享已配对手机。',
                    'Custom invites require desktop 0.12.2 or newer. Paired phones stay private.',
                  ),
                ),
              if (busy) const LinearProgressIndicator(),
              if (error != null)
                Text(
                  error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              if (code != null) ...[
                const SizedBox(height: 14),
                SelectableText(code!, style: const TextStyle(fontSize: 13)),
                TextButton.icon(
                  onPressed: () async {
                    await Clipboard.setData(ClipboardData(text: code!));
                    if (mounted) setState(() => copied = true);
                  },
                  icon: Icon(
                    copied ? Icons.check : Icons.copy_rounded,
                    size: 16,
                  ),
                  label: Text(
                    copied
                        ? t('已复制', 'Copied')
                        : t('复制邀请码', 'Copy invite code'),
                  ),
                ),
              ],
              if (items.isNotEmpty) const Divider(),
              for (final item in items)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(
                    '${t('邀请', 'Invite')} · ${(item['id'] as String).substring(0, 8)}',
                  ),
                  subtitle: Text(
                    item['online'] == true
                        ? t('已连接', 'Online')
                        : item['used'] == true
                        ? t('已兑换 · 离线', 'Redeemed · offline')
                        : t('待使用', 'Pending'),
                  ),
                  trailing: TextButton(
                    onPressed: busy ? null : () => revoke(item['id']),
                    child: Text(t('撤销', 'Revoke')),
                  ),
                ),
            ],
          ),
        ),
      ),
      actions: [
        FilledButton.icon(
          key: const Key('cloud-new-code'),
          onPressed: busy || error != null ? null : () => update('invite'),
          icon: const Icon(Icons.add_rounded, size: 18),
          label: Text(t('生成邀请码', 'Create invite')),
        ),
      ],
    );
  }
}
