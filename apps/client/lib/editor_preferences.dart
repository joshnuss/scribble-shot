import 'dart:convert';
import 'dart:io';

import 'canvas.dart';

/// Local drawing preferences, never synchronized with document history.
class EditorPreferences {
  static const defaults = [
    '#e95656ff',
    '#f2d45cff',
    '#6bb7f1ff',
    '#fafafaff',
    '#252525ff',
  ];
  final usage = <String, int>{};
  final recent = <String>[];
  final widths = <EditorTool, double>{
    EditorTool.pen: 4,
    EditorTool.marker: 8,
    EditorTool.highlighter: 20,
  };
  File? _file;
  Future<void> _saving = Future.value();

  List<String> get quickColors {
    final colors = {...defaults, ...usage.keys}.toList();
    colors.sort((a, b) {
      final count = (usage[b] ?? 0).compareTo(usage[a] ?? 0);
      if (count != 0) return count;
      // Stable default order breaks ties; recency is shown separately.
      return colorsOrder(a).compareTo(colorsOrder(b));
    });
    return colors.take(5).toList();
  }

  int colorsOrder(String color) {
    final index = defaults.indexOf(color);
    return index >= 0
        ? index
        : defaults.length + usage.keys.toList().indexOf(color);
  }

  void selectColor(String color) {
    recent.remove(color);
    recent.insert(0, color);
    if (recent.length > 10) recent.removeLast();
  }

  void recordStroke(String color) {
    usage.update(color, (count) => count + 1, ifAbsent: () => 1);
    selectColor(color);
  }

  Future<void> load(Directory directory) async {
    _file = File('${directory.path}/editor-preferences.json');
    if (!await _file!.exists()) return;
    final json =
        jsonDecode(await _file!.readAsString()) as Map<String, dynamic>;
    bool validColor(String color) =>
        RegExp(r'^#[0-9a-f]{6}ff$').hasMatch(color);
    for (final entry
        in (json['usage'] as Map<String, dynamic>? ?? {}).entries) {
      if (validColor(entry.key) && entry.value is int && entry.value >= 0) {
        usage[entry.key] = entry.value as int;
      }
    }
    for (final color in (json['recent'] as List? ?? []).whereType<String>()) {
      if (validColor(color) && !recent.contains(color) && recent.length < 10) {
        recent.add(color);
      }
    }
    final savedWidths = json['widths'] as Map<String, dynamic>? ?? {};
    for (final tool in widths.keys) {
      final value = savedWidths[tool.name];
      if (value is num && value >= 1 && value <= 32) {
        widths[tool] = value.toDouble();
      }
    }
  }

  Future<void> save() {
    final file = _file;
    if (file == null) return Future.value();
    final contents = jsonEncode({
      'usage': usage,
      'recent': recent,
      'widths': {
        for (final entry in widths.entries) entry.key.name: entry.value,
      },
    });
    return _saving = _saving.catchError((Object _) {}).then((_) async {
      await file.parent.create(recursive: true);
      final temporary = File('${file.path}.tmp');
      await temporary.writeAsString(contents, flush: true);
      await temporary.rename(file.path);
    });
  }
}
