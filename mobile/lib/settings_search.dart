import 'package:flutter/material.dart';
import 'app_language.dart';

class SettingsSearchPage extends StatefulWidget {
  const SettingsSearchPage({super.key, required this.items});
  final Map<String, String> items;
  @override
  State<SettingsSearchPage> createState() => _SettingsSearchPageState();
}

class _SettingsSearchPageState extends State<SettingsSearchPage> {
  String query = '';
  @override
  Widget build(BuildContext context) {
    final needle = query.trim().toLowerCase();
    final matches = widget.items.entries
        .where(
          (entry) => [
            entry.key,
            entry.value,
            tr(context, entry.key),
            tr(context, entry.value),
          ].any((text) => text.toLowerCase().contains(needle)),
        )
        .toList();
    return Scaffold(
      appBar: AppBar(
        title: TextField(
          autofocus: true,
          onChanged: (value) => setState(() => query = value),
          decoration: InputDecoration(
            hintText: tr(context, '搜索设置'),
            border: InputBorder.none,
          ),
        ),
      ),
      body: SafeArea(
        child: matches.isEmpty
            ? Center(child: Text(tr(context, '没有匹配的设置项')))
            : ListView.builder(
                itemCount: matches.length,
                itemBuilder: (context, index) {
                  final item = matches[index];
                  return ListTile(
                    title: Text(tr(context, item.key)),
                    subtitle: item.value.isEmpty
                        ? null
                        : Text(tr(context, item.value)),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => Navigator.pop(context, item.key),
                  );
                },
              ),
      ),
    );
  }
}
