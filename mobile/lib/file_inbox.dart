import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'app_language.dart';
import 'design.dart';

String fileSize(num bytes) => bytes < 1024 * 1024
    ? '${(bytes / 1024).toStringAsFixed(1)} KB'
    : '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';

typedef FileAction = Future<void> Function(String method, String id);

bool _needsAnswer(Map<String, dynamic> file) =>
    ['pending', 'receiving', 'interrupted'].contains(file['state']);

String _kind(Map<String, dynamic> file) {
  final mime = (file['mimeType'] as String? ?? '').toLowerCase();
  final ext = (file['name'] as String? ?? '').split('.').last.toLowerCase();
  if (mime.startsWith('image/') ||
      {
        'jpg',
        'jpeg',
        'png',
        'gif',
        'webp',
        'heic',
        'heif',
        'bmp',
        'avif',
      }.contains(ext)) {
    return '图片';
  }
  if (mime.startsWith('video/') ||
      {'mp4', 'mkv', 'mov', 'webm'}.contains(ext)) {
    return '视频';
  }
  if (mime.startsWith('audio/') ||
      {'m4a', 'mp3', 'wav', 'flac', 'ogg'}.contains(ext)) {
    return '音频';
  }
  if (mime.startsWith('text/') ||
      mime == 'application/pdf' ||
      {
        'pdf',
        'doc',
        'docx',
        'txt',
        'md',
        'xls',
        'xlsx',
        'ppt',
        'pptx',
        'csv',
      }.contains(ext)) {
    return '文档';
  }
  return '其他文件';
}

String _sourceKey(Map<String, dynamic> f) =>
    (f['deviceId'] as String? ?? '').isNotEmpty
    ? 'id:${f['deviceId']}'
    : 'name:${f['sourceName'] ?? ''}';

String _sourceType(Map<String, dynamic> f) =>
    (f['system'] as String? ?? '').isEmpty ? '未知类型' : f['system'] as String;

/// Home keeps one row; the list lives on its own page.
class FileInboxEntry extends StatelessWidget {
  const FileInboxEntry({super.key, required this.files, required this.onOpen});
  final List<Map<String, dynamic>> files;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final waiting = files.where(_needsAnswer).length;
    return SurfaceGroup(
      children: [
        SettingsRow(
          key: const Key('file-inbox-entry'),
          icon: Icons.inbox_outlined,
          title: '来自电脑的文件',
          subtitle: waiting > 0
              ? tr(context, '有文件等待你接收')
              : '${files.length} ${tr(context, '个文件')}',
          onTap: onOpen,
          trailing: waiting > 0 ? const _Badge(color: blue, text: '!') : null,
        ),
      ],
    );
  }
}

class _Badge extends StatelessWidget {
  const _Badge({required this.color, required this.text});
  final Color color;
  final String text;
  @override
  Widget build(BuildContext context) => Container(
    width: 22,
    height: 22,
    alignment: Alignment.center,
    decoration: BoxDecoration(color: color, shape: BoxShape.circle),
    child: Text(
      text,
      style: const TextStyle(
        color: Colors.white,
        fontSize: 12,
        fontWeight: FontWeight.w600,
      ),
    ),
  );
}

class FileInboxPage extends StatefulWidget {
  const FileInboxPage({
    super.key,
    required this.files,
    required this.onAction,
    this.onOpenFolder,
    this.onCleanup,
    this.pageSize = 20,
  });

  /// Updated by the connection page's status polling.
  final ValueNotifier<List<Map<String, dynamic>>> files;
  final FileAction onAction;
  final VoidCallback? onOpenFolder;

  /// Deletes finished files older than the given days (null: all); returns the count.
  final Future<int?> Function(int? olderThanDays)? onCleanup;
  final int pageSize;

  @override
  State<FileInboxPage> createState() => _FileInboxPageState();
}

class _FileInboxPageState extends State<FileInboxPage> {
  late int shown = widget.pageSize;
  final working = <String>{};

  String query = '';
  String? source, deviceType, kind;

  Future<void> filters(List<Map<String, dynamic>> files) async {
    final sources = <String, String>{};
    for (final file in files) {
      sources.putIfAbsent(
        _sourceKey(file),
        () => (file['sourceName'] as String? ?? '').isEmpty
            ? tr(context, '未知设备')
            : file['sourceName'] as String,
      );
    }
    final labelCounts = <String, int>{};
    for (final label in sources.values) {
      labelCounts.update(label, (count) => count + 1, ifAbsent: () => 1);
    }
    sources.updateAll((key, label) {
      if (labelCounts[label] == 1) return label;
      final suffix = key.startsWith('id:')
          ? key.substring(3)
          : tr(context, '未知设备');
      return '$label · ${suffix.length > 6 ? suffix.substring(suffix.length - 6) : suffix}';
    });
    final types = {
      for (final f in files) _sourceType(f): tr(context, _sourceType(f)),
    };
    final kinds = {for (final f in files) _kind(f): tr(context, _kind(f))};
    String? selectedSource = source,
        selectedType = deviceType,
        selectedKind = kind;
    final applied = await showModalBottomSheet<bool>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (sheet) => StatefulBuilder(
        builder: (context, update) {
          Widget choices(
            String label,
            Map<String, String> values,
            String? selected,
            ValueChanged<String?> changed,
          ) => Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                tr(context, label),
                style: Theme.of(context).textTheme.titleSmall,
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  ChoiceChip(
                    label: Text(tr(context, '全部')),
                    selected: selected == null,
                    onSelected: (_) => update(() => changed(null)),
                  ),
                  for (final item in values.entries)
                    ChoiceChip(
                      label: Text(item.value),
                      selected: selected == item.key,
                      onSelected: (_) => update(
                        () => changed(selected == item.key ? null : item.key),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 16),
            ],
          );
          return SafeArea(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  choices(
                    '来源设备',
                    sources,
                    selectedSource,
                    (v) => selectedSource = v,
                  ),
                  choices('设备类型', types, selectedType, (v) => selectedType = v),
                  choices('文件类型', kinds, selectedKind, (v) => selectedKind = v),
                  FilledButton(
                    onPressed: () => Navigator.pop(sheet, true),
                    child: Text(tr(context, '应用筛选')),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
    if (applied != true || !mounted) return;
    setState(() {
      source = selectedSource;
      deviceType = selectedType;
      kind = selectedKind;
      shown = widget.pageSize;
    });
  }

  Future<void> cleanup() async {
    final days = await showModalBottomSheet<int>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
              child: Text(
                tr(context, '清理旧文件'),
                style: Theme.of(context).textTheme.titleLarge,
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
              child: Text(
                tr(context, '会从手机上删除这些文件。等待接收的文件不受影响。'),
                style: const TextStyle(fontSize: 13, color: muted),
              ),
            ),
            // 0 stands for every finished file; the sheet result cannot be null-valued.
            for (final choice in const {
              7: '7 天前的文件',
              30: '30 天前的文件',
              0: '全部文件',
            }.entries)
              ListTile(
                key: Key('cleanup-${choice.key}'),
                title: Text(tr(context, choice.value)),
                onTap: () => Navigator.pop(sheetContext, choice.key),
              ),
            const SizedBox(height: 12),
          ],
        ),
      ),
    );
    if (days == null || !mounted) return;
    final count = await widget.onCleanup!(days == 0 ? null : days);
    if (count == null || !mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            count == 0
                ? tr(context, '没有符合条件的文件')
                : '${tr(context, '已清理')} $count ${tr(context, '个文件')}',
          ),
        ),
      );
  }

  Future<void> act(String method, String id) async {
    if (working.contains(id)) return;
    setState(() => working.add(id));
    try {
      await widget.onAction(method, id);
    } finally {
      if (mounted) setState(() => working.remove(id));
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(tr(context, '来自电脑的文件')),
      actions: [
        if (widget.onOpenFolder != null)
          IconButton(
            key: const Key('file-inbox-folder'),
            tooltip: tr(context, '打开文件夹'),
            onPressed: widget.onOpenFolder,
            icon: const Icon(Icons.folder_open_outlined),
          ),
        if (widget.onCleanup != null)
          IconButton(
            key: const Key('file-inbox-cleanup'),
            tooltip: tr(context, '清理旧文件'),
            onPressed: cleanup,
            icon: const Icon(Icons.delete_sweep_outlined),
          ),
        const SizedBox(width: 8),
      ],
    ),
    body: SafeArea(
      child: ValueListenableBuilder(
        valueListenable: widget.files,
        builder: (context, files, _) {
          // Files waiting for an answer come first; the rest stay newest first.
          final needle = query.trim().toLowerCase();
          final ordered =
              [
                    ...files.where(_needsAnswer),
                    ...files.where((f) => !_needsAnswer(f)),
                  ]
                  .where(
                    (file) =>
                        (source == null || source == _sourceKey(file)) &&
                        (deviceType == null ||
                            deviceType == _sourceType(file)) &&
                        (kind == null || kind == _kind(file)) &&
                        [
                          file['name'],
                          file['sourceName'],
                          _sourceType(file),
                          tr(context, _kind(file)),
                        ].any(
                          (value) => (value?.toString() ?? '')
                              .toLowerCase()
                              .contains(needle),
                        ),
                  )
                  .toList();
          if (files.isEmpty) {
            return Center(
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Text(
                  tr(context, '还没有收到文件'),
                  key: const Key('file-inbox-empty'),
                  style: const TextStyle(color: muted),
                ),
              ),
            );
          }
          final visible = ordered.take(shown).toList();
          final remaining = ordered.length - visible.length;
          return Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 560),
              child: Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 4, 12, 8),
                    child: Row(
                      children: [
                        Expanded(
                          child: TextField(
                            key: const Key('file-search'),
                            onChanged: (v) => setState(() {
                              query = v;
                              shown = widget.pageSize;
                            }),
                            decoration: InputDecoration(
                              prefixIcon: const Icon(Icons.search),
                              hintText: tr(context, '搜索文件或设备'),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        IconButton.filledTonal(
                          key: const Key('file-filters'),
                          tooltip: tr(context, '筛选'),
                          isSelected:
                              source != null ||
                              deviceType != null ||
                              kind != null,
                          onPressed: () => filters(files),
                          icon: const Icon(Icons.tune),
                        ),
                      ],
                    ),
                  ),
                  if (source != null || deviceType != null || kind != null)
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      child: Row(
                        spacing: 8,
                        children: [
                          if (source != null)
                            InputChip(
                              label: Text(
                                files
                                            .where(
                                              (f) => _sourceKey(f) == source,
                                            )
                                            .firstOrNull?['sourceName']
                                        as String? ??
                                    tr(context, '未知设备'),
                              ),
                              onDeleted: () => setState(() {
                                source = null;
                                shown = widget.pageSize;
                              }),
                            ),
                          if (deviceType != null)
                            InputChip(
                              label: Text(tr(context, deviceType!)),
                              onDeleted: () => setState(() {
                                deviceType = null;
                                shown = widget.pageSize;
                              }),
                            ),
                          if (kind != null)
                            InputChip(
                              label: Text(tr(context, kind!)),
                              onDeleted: () => setState(() {
                                kind = null;
                                shown = widget.pageSize;
                              }),
                            ),
                        ],
                      ),
                    ),
                  if (ordered.isEmpty)
                    Expanded(child: Center(child: Text(tr(context, '没有匹配的文件'))))
                  else
                    Expanded(
                      child: ListView.builder(
                        key: const Key('file-inbox-list'),
                        padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
                        itemCount: visible.length + 2,
                        itemBuilder: (context, index) {
                          if (index == 0) {
                            return Padding(
                              padding: const EdgeInsets.fromLTRB(8, 0, 8, 12),
                              child: Text(
                                tr(
                                  context,
                                  '图片和视频可保存到相册，其他文件保存在下载/PhoneBridge。',
                                ),
                                style: const TextStyle(
                                  fontSize: 12,
                                  color: muted,
                                ),
                              ),
                            );
                          }
                          if (index == visible.length + 1) {
                            if (remaining <= 0) return const SizedBox.shrink();
                            return Padding(
                              padding: const EdgeInsets.only(top: 8),
                              child: TextButton(
                                key: const Key('file-inbox-more'),
                                onPressed: () =>
                                    setState(() => shown += widget.pageSize),
                                child: Text(
                                  '${tr(context, '显示更多')} ($remaining)',
                                ),
                              ),
                            );
                          }
                          final file = visible[index - 1];
                          return FileRow(
                            file: file,
                            busy: working.contains(file['id']),
                            onAction: act,
                          );
                        },
                      ),
                    ),
                ],
              ),
            ),
          );
        },
      ),
    ),
  );
}

class FileRow extends StatelessWidget {
  const FileRow({
    super.key,
    required this.file,
    required this.busy,
    required this.onAction,
  });
  final Map<String, dynamic> file;
  final bool busy;
  final FileAction onAction;

  void viewFile(BuildContext context, String id, String name) {
    if (_kind(file) != '图片') {
      onAction('openFilePreview', id);
      return;
    }
    final image = const MethodChannel(
      'dev.phonebridge/control',
    ).invokeMethod<Uint8List>('filePreviewImage', {'id': id});
    Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (context) => Scaffold(
          appBar: AppBar(
            title: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
          body: SafeArea(
            child: FutureBuilder<Uint8List?>(
              future: image,
              builder: (context, snapshot) {
                if (snapshot.connectionState != ConnectionState.done) {
                  return const Center(child: CircularProgressIndicator());
                }
                final bytes = snapshot.data;
                if (bytes == null || bytes.isEmpty) {
                  return Center(child: Text(tr(context, '无法预览此图片')));
                }
                return InteractiveViewer(
                  key: const Key('received-image-viewer'),
                  maxScale: 6,
                  child: SizedBox.expand(
                    child: Image.memory(
                      bytes,
                      fit: BoxFit.contain,
                      errorBuilder: (_, _, _) =>
                          Center(child: Text(tr(context, '无法预览此图片'))),
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final id = file['id'] as String;
    final state = file['state'] as String?;
    final name = file['name'] as String? ?? '';
    final error = file['error'] as String? ?? '';
    final VoidCallback? openPreview =
        state == 'received' && !busy && _canOpen(file)
        ? () => viewFile(context, id, name)
        : null;
    final count = file['transferred'];
    final total = file['size'];
    final progress = count is num && total is num && total > 0
        ? (count / total).clamp(0.0, 1.0)
        : null;
    final stateText = tr(context, switch (state) {
      'pending' => file['autoReceiveEnabled'] == true ? '等待自动接收' : '等待你接收',
      'interrupted' => '等待重连后续传',
      'receiving' => file['saving'] == true ? '正在保存文件' : '正在接收并校验…',
      'received' => '已接收',
      'declined' => '已拒绝',
      'expired' => '文件已过期，请让电脑重新发送',
      'cancelled' => '传输已取消',
      _ => '接收失败，请让电脑重新发送',
    });
    final details = [
      if ((file['sourceName'] as String? ?? '').isNotEmpty) file['sourceName'],
      fileSize(file['size'] as num? ?? 0),
      if (state != 'received') stateText,
      if (progress != null && (state == 'receiving' || state == 'interrupted'))
        (progress * 100).floor().toString() + '%',
      if (state == 'received')
        tr(
          context,
          file['location'] == 'gallery' ? '已保存到相册' : '已保存到下载/PhoneBridge',
        ),
      if ((state == 'pending' ||
              state == 'interrupted' ||
              (state == 'receiving' && progress == null)) &&
          file['expiresAt'] is num)
        '${tr(context, '有效至')} ${TimeOfDay.fromDateTime(DateTime.fromMillisecondsSinceEpoch((file['expiresAt'] as num).toInt())).format(context)}',
    ].join(' · ');
    return Container(
      key: Key('file-$id'),
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.fromLTRB(14, 10, 4, 10),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Semantics(
                label: openPreview != null
                    ? '${tr(context, '预览文件')} · $name'
                    : null,
                child: InkWell(
                  key: Key('preview-$id'),
                  onTap: openPreview,
                  borderRadius: BorderRadius.circular(10),
                  child: Container(
                    clipBehavior: Clip.antiAlias,
                    width: 48,
                    height: 48,
                    decoration: BoxDecoration(
                      color: const Color(0xFFF0F3F8),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: _FileThumbnail(
                      key: ValueKey((id, state, file['time'])),
                      id: id,
                      kind: _kind(file),
                      received: state == 'received',
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: InkWell(
                  onTap: openPreview,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: ink,
                          fontSize: 14,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        details,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 12, color: muted),
                      ),
                    ],
                  ),
                ),
              ),
              ...actions(context, id, state),
            ],
          ),
          if (error.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(left: 52, top: 4, right: 10),
              child: Text(
                tr(context, error),
                style: const TextStyle(color: Color(0xFFA34726), fontSize: 12),
              ),
            ),
          if (state == 'receiving' || state == 'interrupted')
            Padding(
              padding: const EdgeInsets.only(left: 52, top: 8, right: 10),
              child: LinearProgressIndicator(value: progress, minHeight: 3),
            ),
        ],
      ),
    );
  }

  List<Widget> actions(BuildContext context, String id, String? state) {
    final compact = ButtonStyle(
      visualDensity: VisualDensity.compact,
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      padding: const WidgetStatePropertyAll(
        EdgeInsets.symmetric(horizontal: 14),
      ),
      minimumSize: const WidgetStatePropertyAll(Size(0, 34)),
      textStyle: WidgetStatePropertyAll(
        Theme.of(context).textTheme.labelLarge?.copyWith(fontSize: 13),
      ),
    );
    if (state == 'pending') {
      return [
        const SizedBox(width: 8),
        // Large accessibility text shrinks the label instead of overflowing.
        Flexible(
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: FilledButton(
              key: Key('receive-$id'),
              style: compact,
              onPressed: busy ? null : () => onAction('receiveFile', id),
              child: Text(tr(context, '接收')),
            ),
          ),
        ),
        IconButton(
          key: Key('decline-$id'),
          tooltip: tr(context, '拒绝'),
          visualDensity: VisualDensity.compact,
          onPressed: busy ? null : () => onAction('declineFile', id),
          icon: const Icon(Icons.close_rounded, size: 20),
        ),
      ];
    }
    if (file['canCancel'] == true) {
      return [
        IconButton(
          key: Key('cancel-$id'),
          tooltip: tr(context, '取消传输'),
          onPressed: busy ? null : () => onAction('cancelFile', id),
          icon: const Icon(Icons.close, size: 20),
        ),
      ];
    }
    if (state == 'receiving' || state == 'interrupted')
      return const [SizedBox(width: 10)];
    return [
      if (state == 'received')
        IconButton(
          key: Key('share-$id'),
          tooltip: tr(context, '分享'),
          visualDensity: VisualDensity.compact,
          color: blue,
          onPressed: busy ? null : () => onAction('shareFile', id),
          icon: const Icon(Icons.ios_share_rounded, size: 20),
        ),
      PopupMenuButton<String>(
        key: Key('more-$id'),
        tooltip: tr(context, '更多'),
        enabled: !busy,
        icon: const Icon(Icons.more_vert_rounded, size: 20, color: muted),
        onSelected: (method) => onAction(method, id),
        itemBuilder: (context) => [
          PopupMenuItem(
            key: Key('remove-$id'),
            value: 'removeReceivedFile',
            child: Text(tr(context, '移除')),
          ),
        ],
      ),
    ];
  }
}

bool _canOpen(Map<String, dynamic> file) {
  if (file['canPreview'] is bool) return file['canPreview'] as bool;
  final mime = file['mimeType'] as String? ?? '';
  return ['image/', 'video/', 'audio/', 'text/'].any(mime.startsWith) ||
      mime == 'application/pdf';
}

class _FileThumbnail extends StatefulWidget {
  const _FileThumbnail({
    super.key,
    required this.id,
    required this.kind,
    required this.received,
  });
  final String id, kind;
  final bool received;
  @override
  State<_FileThumbnail> createState() => _FileThumbnailState();
}

class _FileThumbnailState extends State<_FileThumbnail> {
  late final Future<Uint8List?>? thumb =
      widget.received && {'图片', '视频', '文档'}.contains(widget.kind)
      ? const MethodChannel(
          'dev.phonebridge/control',
        ).invokeMethod<Uint8List>('fileThumbnail', {'id': widget.id})
      : null;

  @override
  Widget build(BuildContext context) {
    final icon = Icon(
      switch (widget.kind) {
        '图片' => Icons.image_outlined,
        '视频' => Icons.movie_outlined,
        '音频' => Icons.audiotrack,
        '文档' => Icons.description_outlined,
        _ => Icons.insert_drive_file_outlined,
      },
      size: 22,
      color: muted,
    );
    return FutureBuilder<Uint8List?>(
      future: thumb,
      builder: (context, snapshot) {
        final bytes = snapshot.data;
        if (bytes == null || bytes.isEmpty) return icon;
        return Image.memory(
          bytes,
          fit: BoxFit.cover,
          errorBuilder: (_, _, _) => icon,
        );
      },
    );
  }
}
