import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'app_language.dart';
import 'design.dart';

/// How the phone shows that an AI task is controlling it. Persists independently of consent.
class ControlIndicatorSetting extends StatefulWidget {
  const ControlIndicatorSetting({super.key});
  @override
  State<ControlIndicatorSetting> createState() => _ControlIndicatorSettingState();
}

class _ControlIndicatorSettingState extends State<ControlIndicatorSetting> {
  static const channel = MethodChannel('dev.phonebridge/control');
  static const labels = {'cyber': '赛博光效', 'blue': '蓝色边框', 'off': '不显示'};
  String mode = 'cyber';
  String? error;
  bool loading = true, saving = false;

  @override
  void initState() {
    super.initState();
    unawaited(load());
  }

  Future<void> load() async {
    setState(() {
      loading = true;
      error = null;
    });
    try {
      final value = await channel.invokeMethod<String>('getControlIndicatorStyle');
      if (mounted && labels.containsKey(value)) setState(() => mode = value!);
    } on PlatformException {
      if (mounted) setState(() => error = '无法读取控制提示设置，请重试');
    } on MissingPluginException {
      if (mounted) setState(() => error = '无法读取控制提示设置，请重试');
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  Future<void> select(String value) async {
    setState(() {
      saving = true;
      error = null;
    });
    try {
      await channel.invokeMethod<Object?>('setControlIndicatorStyle', {
        'style': value,
      });
      if (mounted) setState(() => mode = value);
    } on PlatformException {
      if (mounted) setState(() => error = '无法保存控制提示设置，请重试');
    } on MissingPluginException {
      if (mounted) setState(() => error = '无法保存控制提示设置，请重试');
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  Future<void> choose() async {
    final choice = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: SingleChildScrollView(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  tr(context, 'AI 控制提示'),
                  style: Theme.of(context).textTheme.titleLarge,
                ),
                const SizedBox(height: 12),
                Text(
                  tr(
                    context,
                    'AI 控制手机时在屏幕四周显示光效，你自己用手机时自动隐藏。光效不会挡住点击，也不会出现在 AI 的截图里。',
                  ),
                  style: const TextStyle(color: muted, height: 1.6),
                ),
                const SizedBox(height: 12),
                for (final entry in labels.entries)
                  Material(
                    color: Colors.transparent,
                    borderRadius: BorderRadius.circular(14),
                    clipBehavior: Clip.antiAlias,
                    child: ListTile(
                      key: Key('control-indicator-${entry.key}'),
                      title: Text(tr(context, entry.value)),
                      trailing: mode == entry.key
                          ? const Icon(Icons.check_rounded)
                          : null,
                      onTap: () => Navigator.pop(context, entry.key),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
    if (choice != null && mounted) await select(choice);
  }

  @override
  Widget build(BuildContext context) => SettingsRow(
    key: const Key('control-indicator-setting'),
    icon: Icons.blur_on_rounded,
    title: 'AI 控制提示',
    subtitle: error ?? labels[mode]!,
    onTap: loading || saving
        ? null
        : error != null && loading == false
        ? () async {
            await load();
            if (mounted && error == null) await choose();
          }
        : choose,
  );
}
