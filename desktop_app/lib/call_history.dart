import 'dart:async';

import 'package:flutter/material.dart';
import 'backend.dart';
import 'design.dart';
import 'desktop_activity.dart' show Translate;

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
  'started': ('结果待确认', 'Pending'),
  'completed': ('成功', 'Succeeded'),
  'failed': ('失败', 'Failed'),
  'uncertain': ('结果未知', 'Outcome unknown'),
};

const _outcomes = {
  'unknown': ('未知', 'Unknown'),
  'device_reported_success': ('设备报告成功', 'Device reported success'),
  'device_reported_error': ('设备报告错误', 'Device reported an error'),
  'not_dispatched': ('未发送到设备', 'Not dispatched'),
};

const _paramLabels = {
  'packageName': ('应用包名', 'App package'),
  'action': ('动作', 'Action'),
  'textLength': ('输入字符数', 'Input length'),
  'x': ('横坐标', 'X'),
  'y': ('纵坐标', 'Y'),
  'x1': ('起点 X', 'Start X'),
  'y1': ('起点 Y', 'Start Y'),
  'x2': ('终点 X', 'End X'),
  'y2': ('终点 Y', 'End Y'),
  'durationMs': ('手势时长（毫秒）', 'Gesture duration (ms)'),
};

String _label(Map<String, (String, String)> labels, String value, Translate t) {
  final words = labels[value];
  return words == null ? value : t(words.$1, words.$2);
}

String _date(DateTime date) => date.toIso8601String().split('T').first;
String _timestamp(String value) {
  final local = DateTime.tryParse(value)?.toLocal();
  if (local == null) return '—';
  return '${_date(local)} ${local.toIso8601String().substring(11, 19)}';
}

String _duration(int? ms) {
  if (ms == null) return '—';
  if (ms < 1000) return '$ms ms';
  if (ms < 60000) return '${ms % 1000 == 0 ? ms ~/ 1000 : ms / 1000} s';
  final d = Duration(milliseconds: ms);
  return d.inHours == 0
      ? '${d.inMinutes} min ${d.inSeconds % 60} s'
      : '${d.inHours} h ${d.inMinutes % 60} min';
}

typedef _Filters = ({
  String status,
  String method,
  String device,
  String from,
  String to,
});
const _all = (status: '', method: '', device: '', from: '', to: '');

class CallHistory extends StatefulWidget {
  const CallHistory({
    required this.controller,
    required this.t,
    required this.active,
    required this.wide,
    super.key,
  });
  final DesktopController controller;
  final Translate t;
  final bool active, wide;
  @override
  State<CallHistory> createState() => _CallHistoryState();
}

class _CallHistoryState extends State<CallHistory> {
  final search = TextEditingController();
  final scroll = ScrollController();
  Timer? debounce;
  int generation = 0, page = 1;
  bool loading = true, failed = false;
  late bool wasReady;
  _Filters filters = _all;
  OperationHistoryPage? result;
  Translate get t => widget.t;

  @override
  void initState() {
    super.initState();
    wasReady = widget.controller.ready;
    _load(1);
  }

  @override
  void didUpdateWidget(CallHistory oldWidget) {
    super.didUpdateWidget(oldWidget);
    final nowReady = widget.controller.ready;
    final serviceStarted = !wasReady && nowReady;
    wasReady = nowReady;
    if (widget.active &&
        (!oldWidget.active ||
            serviceStarted ||
            oldWidget.controller != widget.controller)) {
      _load(page);
    }
  }

  @override
  void dispose() {
    debounce?.cancel();
    search.dispose();
    scroll.dispose();
    super.dispose();
  }

  void _searchChanged(String value) {
    debounce?.cancel();
    ++generation;
    setState(() {
      page = 1;
      loading = true;
      failed = false;
      result = null;
    });
    debounce = Timer(const Duration(milliseconds: 300), () => _load(1));
  }

  Future<void> _load(int target) async {
    debounce?.cancel();
    final ticket = ++generation;
    setState(() {
      page = target;
      loading = true;
      failed = false;
      result = null;
    });
    if (scroll.hasClients) scroll.jumpTo(0);
    final to = DateTime.tryParse(filters.to);
    final query = {
      'page': target,
      'pageSize': 25,
      if (search.text.trim().isNotEmpty) 'query': search.text.trim(),
      if (filters.status.isNotEmpty) 'status': filters.status,
      if (filters.method.isNotEmpty) 'method': filters.method,
      if (filters.device.isNotEmpty) 'deviceId': filters.device,
      if (filters.from.isNotEmpty)
        'from': DateTime.parse(filters.from).toUtc().toIso8601String(),
      if (to != null)
        'to': DateTime(
          to.year,
          to.month,
          to.day + 1,
        ).subtract(const Duration(milliseconds: 1)).toUtc().toIso8601String(),
    };
    try {
      final next = await widget.controller.readOperationHistory(query);
      if (!mounted || ticket != generation) return;
      setState(() {
        result = next;
        page = next.page;
        loading = false;
      });
    } catch (_) {
      if (!mounted || ticket != generation) return;
      setState(() {
        failed = true;
        loading = false;
      });
    }
  }

  Future<void> _chooseFilters(Map<String, String> names) async {
    final next = await showDialog<_Filters>(
      context: context,
      builder: (_) => _FilterDialog(t: t, initial: filters, devices: names),
    );
    if (next == null || !mounted) return;
    filters = next;
    _load(1);
  }

  void _detail(Map<String, dynamic> row, Map<String, String> names) {
    final method = row['method'] as String;
    final device = row['deviceId'];
    final params = row['auditParams'];
    final fields = <(String, String)>[
      (t('调用方法', 'Method'), method),
      (t('状态', 'Status'), _label(_states, row['status'], t)),
      if (row['outcome'] case final String outcome)
        (t('执行结果', 'Outcome'), _label(_outcomes, outcome, t)),
      (
        t('记录时间（UTC）', 'Recorded at (UTC)'),
        DateTime.parse(row['time']).toUtc().toIso8601String(),
      ),
      if (row['startedAt'] case final String start)
        (
          t('开始时间（UTC）', 'Started at (UTC)'),
          DateTime.tryParse(start)?.toUtc().toIso8601String() ?? '—',
        ),
      (
        t('调用耗时', 'Call duration'),
        row['durationMs'] is int ? '${row['durationMs']} ms' : '—',
      ),
      if (row['errorCode'] case final String error)
        (t('错误码', 'Error code'), error),
      if (row['requestId'] case final String id) (t('调用 ID', 'Request ID'), id),
      if (device is String) ...[
        if (names[device] != null && names[device] != device)
          (t('设备', 'Device'), names[device]!),
        (t('设备 ID', 'Device ID'), device),
      ],
      if (row['connectionId'] case final String id)
        (t('连接 ID', 'Connection ID'), id),
      if (row['controlId'] case final String id)
        (t('控制会话 ID', 'Control session ID'), id),
      if (row['controlEvent'] case final String event)
        (t('控制事件', 'Control event'), _label(_events, event, t)),
      if (row['controlDurationMs'] case final int duration)
        (t('已知控制时长', 'Known control time'), '$duration ms'),
      if (params is Map)
        for (final entry in _paramLabels.entries)
          if (params[entry.key] is String || params[entry.key] is num)
            (t(entry.value.$1, entry.value.$2), '${params[entry.key]}'),
    ];
    showDialog<void>(
      context: context,
      builder: (dialog) => AlertDialog(
        constraints: const BoxConstraints(maxWidth: 560),
        scrollable: true,
        title: Row(
          children: [
            Expanded(child: Text(_label(_methods, method, t))),
            IconButton(
              tooltip: t('关闭', 'Close'),
              onPressed: () => Navigator.pop(dialog),
              icon: const Icon(Icons.close),
            ),
          ],
        ),
        content: SizedBox(
          width: 450,
          child: SelectionArea(
            child: Column(
              children: [
                for (final field in fields)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 5),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          flex: 2,
                          child: Text(
                            field.$1,
                            style: const TextStyle(color: muted),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          flex: 3,
                          child: Text(
                            field.$2,
                            style: const TextStyle(color: ink),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final data = result;
    final names = {
      for (final phone
          in widget.controller.status?.devices ?? <DesktopDevice>[])
        phone.id: phone.displayName,
    };
    final activeLabels = [
      if (filters.status.isNotEmpty) _label(_states, filters.status, t),
      if (filters.method.isNotEmpty) _label(_methods, filters.method, t),
      if (filters.device.isNotEmpty) names[filters.device] ?? filters.device,
      if (filters.from.isNotEmpty || filters.to.isNotEmpty)
        '${filters.from.isEmpty ? '…' : filters.from} – ${filters.to.isEmpty ? '…' : filters.to}',
    ];
    final wide = widget.wide;
    final toolbar = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                t('调用记录', 'Call history'),
                style: Theme.of(context).textTheme.headlineMedium,
              ),
            ),
            IconButton(
              tooltip: t('刷新', 'Refresh'),
              icon: const Icon(Icons.refresh_rounded),
              onPressed: () => _load(page),
            ),
          ],
        ),
        const SizedBox(height: 14),
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: search,
                onChanged: _searchChanged,
                onSubmitted: (_) => _load(1),
                maxLength: 120,
                decoration: InputDecoration(
                  hintText: t('搜索调用记录', 'Search call history'),
                  counterText: '',
                  prefixIcon: const Icon(Icons.search_rounded),
                  suffixIcon: search.text.isEmpty
                      ? null
                      : IconButton(
                          tooltip: t('清空搜索', 'Clear search'),
                          icon: const Icon(Icons.close_rounded),
                          onPressed: () {
                            search.clear();
                            _load(1);
                          },
                        ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            TextButton.icon(
              icon: const Icon(Icons.tune_rounded, size: 19),
              label: Text(
                activeLabels.isEmpty
                    ? t('筛选', 'Filters')
                    : t(
                        '筛选 (${activeLabels.length})',
                        'Filters (${activeLabels.length})',
                      ),
              ),
              onPressed: () => _chooseFilters(names),
            ),
          ],
        ),
        if (activeLabels.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    activeLabels.join(' · '),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                TextButton(
                  onPressed: () {
                    filters = _all;
                    _load(1);
                  },
                  child: Text(t('清除筛选', 'Clear filters')),
                ),
              ],
            ),
          ),
        const SizedBox(height: 14),
        if (data != null)
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _metric(t('匹配记录', 'Matching records'), '${data.total}'),
              _metric(
                t('累计调用耗时', 'Total call time'),
                _duration(data.totalDurationMs),
                exactMs: data.totalDurationMs,
              ),
              _metric(
                t('已知控制时长', 'Known control time'),
                _duration(data.controlDurationMs),
                exactMs: data.controlDurationMs,
              ),
            ],
          ),
        const SizedBox(height: 14),
      ],
    );
    final content = switch ((loading, failed, data?.rows.isEmpty)) {
      (true, _, _) => const LinearProgressIndicator(),
      (_, true, _) => Text(
        t(
          '无法读取调用记录，请确认桌面服务已启动，再点刷新。',
          'Could not read call history. Start the desktop service and refresh.',
        ),
      ),
      (_, _, true) => Text(
        search.text.trim().isEmpty && filters == _all
            ? t('暂无调用记录', 'No calls recorded yet.')
            : t('没有匹配的记录', 'No matching records.'),
      ),
      _ => null,
    };
    final pager = data == null || data.total == 0
        ? null
        : Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              Text(
                t(
                  '第 ${data.page} / ${data.pages} 页',
                  'Page ${data.page} of ${data.pages}',
                ),
              ),
              const SizedBox(width: 8),
              IconButton(
                tooltip: t('上一页', 'Previous page'),
                onPressed: data.page > 1 ? () => _load(page - 1) : null,
                icon: const Icon(Icons.chevron_left),
              ),
              IconButton(
                tooltip: t('下一页', 'Next page'),
                onPressed: data.page < data.pages
                    ? () => _load(page + 1)
                    : null,
                icon: const Icon(Icons.chevron_right),
              ),
            ],
          );

    return Padding(
      padding: EdgeInsets.fromLTRB(
        wide ? 28 : 20,
        wide ? 36 : 20,
        wide ? 40 : 20,
        wide ? 20 : 8,
      ),
      child: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 980),
          child: LayoutBuilder(
            builder: (context, bounds) {
              final table =
                  bounds.maxWidth >= 680 &&
                  MediaQuery.textScalerOf(context).scale(14) <= 17;
              final header = table && data != null && data.rows.isNotEmpty
                  ? _columns([
                      t('记录时间', 'Recorded at'),
                      t('操作', 'Operation'),
                      t('设备', 'Device'),
                      t('状态', 'Status'),
                      t('调用耗时', 'Duration'),
                    ], header: true)
                  : null;
              // Keep only the records scrolling when the window has room for the controls.
              final pinned =
                  bounds.maxHeight >= 470 &&
                  MediaQuery.textScalerOf(context).scale(14) <= 21;
              final list = CustomScrollView(
                controller: scroll,
                slivers: [
                  if (!pinned) SliverToBoxAdapter(child: toolbar),
                  if (header != null && !pinned)
                    SliverToBoxAdapter(child: header),
                  if (content != null)
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        child: content,
                      ),
                    ),
                  if (data != null)
                    SliverList.separated(
                      itemCount: data.rows.length,
                      itemBuilder: (context, i) =>
                          _row(data.rows[i], names, table),
                      separatorBuilder: (_, _) => const Divider(),
                    ),
                  if (pager != null && !pinned)
                    SliverToBoxAdapter(child: pager),
                ],
              );
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (pinned) toolbar,
                  if (pinned && header != null) header,
                  Expanded(child: list),
                  if (pager != null && pinned) pager,
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _metric(String label, String value, {int? exactMs}) => Expanded(
    child: Tooltip(
      message: exactMs == null ? '' : '$exactMs ms',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: const TextStyle(fontSize: 12, color: muted)),
          Text(
            value,
            style: const TextStyle(
              fontSize: 18,
              color: ink,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    ),
  );

  Widget _columns(
    List<String> values, {
    bool header = false,
    Color? statusColor,
  }) => Padding(
    padding: EdgeInsets.symmetric(horizontal: 12, vertical: header ? 8 : 14),
    child: Row(
      children: [
        for (var i = 0; i < values.length; i++)
          Expanded(
            flex: [25, 21, 21, 17, 12][i],
            child: Padding(
              padding: const EdgeInsets.only(right: 8),
              child: Text(
                values[i],
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: header ? 12 : 14,
                  color: header
                      ? muted
                      : i == 3
                      ? statusColor
                      : ink,
                ),
              ),
            ),
          ),
        SizedBox(
          width: 18,
          child: header
              ? null
              : const Icon(Icons.chevron_right, size: 18, color: muted),
        ),
      ],
    ),
  );

  Widget _row(Map<String, dynamic> row, Map<String, String> names, bool table) {
    final time = _timestamp(row['time']);
    final method = row['controlEvent'] is String
        ? _label(_events, row['controlEvent'], t)
        : _label(_methods, row['method'], t);
    final status = _label(_states, row['status'], t);
    final device = names[row['deviceId']] ?? row['deviceId'] as String? ?? '—';
    final duration = _duration(row['durationMs'] as int?);
    final statusColor = row['status'] == 'failed'
        ? Theme.of(context).colorScheme.error
        : muted;
    return Material(
      color: Colors.white,
      child: InkWell(
        onTap: () => _detail(row, names),
        child: table
            ? _columns([
                time,
                method,
                device,
                status,
                duration,
              ], statusColor: statusColor)
            : Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            method,
                            style: const TextStyle(
                              fontWeight: FontWeight.w600,
                              color: ink,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            status,
                            textAlign: TextAlign.end,
                            style: TextStyle(color: statusColor),
                          ),
                        ),
                        const SizedBox(width: 4),
                        const Icon(Icons.chevron_right, size: 18, color: muted),
                      ],
                    ),
                    Text(
                      [
                        time,
                        device,
                        if (row['durationMs'] != null) duration,
                      ].join(' · '),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 12, color: muted),
                    ),
                  ],
                ),
              ),
      ),
    );
  }
}

class _FilterDialog extends StatefulWidget {
  const _FilterDialog({
    required this.t,
    required this.initial,
    required this.devices,
  });
  final Translate t;
  final _Filters initial;
  final Map<String, String> devices;
  @override
  State<_FilterDialog> createState() => _FilterDialogState();
}

class _FilterDialogState extends State<_FilterDialog> {
  final form = GlobalKey<FormState>();
  late final device = TextEditingController(text: widget.initial.device);
  late String status = widget.initial.status, method = widget.initial.method;
  late String from = widget.initial.from, to = widget.initial.to;
  Translate get t => widget.t;

  @override
  void dispose() {
    device.dispose();
    super.dispose();
  }

  Widget _choice(
    String title,
    String value,
    Map<String, (String, String)> choices,
    ValueChanged<String> change,
  ) => DropdownButtonFormField<String>(
    initialValue: value,
    isExpanded: true,
    decoration: InputDecoration(labelText: title),
    items: [
      DropdownMenuItem(value: '', child: Text(t('全部', 'All'))),
      for (final entry in choices.entries)
        DropdownMenuItem(
          value: entry.key,
          child: Text(
            t(entry.value.$1, entry.value.$2),
            overflow: TextOverflow.ellipsis,
          ),
        ),
    ],
    onChanged: (value) {
      if (value != null) change(value);
    },
  );

  Widget _day(bool start) => TextFormField(
    initialValue: start ? from : to,
    decoration: InputDecoration(
      labelText: start ? t('开始日期', 'From date') : t('结束日期', 'Through date'),
      hintText: 'YYYY-MM-DD',
      helperText: t('本地日期', 'Local date'),
    ),
    onChanged: (value) {
      if (start) {
        from = value.trim();
      } else {
        to = value.trim();
      }
    },
    validator: (value) {
      final raw = value?.trim() ?? '';
      if (raw.isEmpty) return null;
      final parsed = DateTime.tryParse(raw);
      if (!RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(raw) ||
          parsed == null ||
          _date(parsed) != raw) {
        return t('日期无效', 'Invalid date');
      }
      if (!start && from.isNotEmpty && raw.compareTo(from) < 0) {
        return t('早于开始日期', 'Before start date');
      }
      return null;
    },
  );

  @override
  Widget build(BuildContext context) => AlertDialog(
    constraints: const BoxConstraints(maxWidth: 490),
    scrollable: true,
    title: Text(t('筛选调用记录', 'Filter call history')),
    content: SizedBox(
      width: 400,
      child: Form(
        key: form,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _choice(t('状态', 'Status'), status, _states, (s) => status = s),
            const SizedBox(height: 12),
            _choice(t('调用方法', 'Method'), method, _methods, (m) => method = m),
            const SizedBox(height: 12),
            TextFormField(
              controller: device,
              maxLength: 120,
              decoration: InputDecoration(
                labelText: t('设备 ID', 'Device ID'),
                counterText: '',
                suffixIcon: widget.devices.isEmpty
                    ? null
                    : PopupMenuButton<String>(
                        tooltip: t('选择设备', 'Choose a device'),
                        icon: const Icon(Icons.arrow_drop_down),
                        onSelected: (id) => device.text = id,
                        itemBuilder: (_) => [
                          for (final entry in widget.devices.entries)
                            PopupMenuItem(
                              value: entry.key,
                              child: Text('${entry.value} · ${entry.key}'),
                            ),
                        ],
                      ),
              ),
            ),
            const SizedBox(height: 12),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: _day(true)),
                const SizedBox(width: 10),
                Expanded(child: _day(false)),
              ],
            ),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: Text(t('取消', 'Cancel')),
      ),
      FilledButton(
        onPressed: () {
          if (form.currentState!.validate()) {
            Navigator.pop(context, (
              status: status,
              method: method,
              device: device.text.trim(),
              from: from,
              to: to,
            ));
          }
        },
        child: Text(t('应用筛选', 'Apply filters')),
      ),
    ],
  );
}
