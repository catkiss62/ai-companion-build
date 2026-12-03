import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../../features/video/video_records.dart';
import '../database/app_database.dart';

/// Reports machine-generated sampling metadata from the two latest completed
/// shares. Image bytes, subtitles, observations, titles and URLs stay private.
class VideoSamplingDiagnostic {
  static const _sampleLabel = '画面采样（毫秒）：';
  static final _integerList = RegExp(r'^\d+(?:,\s*\d+)*$');

  static List<int> _numbers(String line, String label, int max) {
    if (!line.startsWith(label)) return const [];
    final raw = line.substring(label.length).trim();
    if (raw.length > 2048 || !_integerList.hasMatch(raw)) return const [];
    return [
      for (final n in raw.split(',').take(128))
        if (int.tryParse(n.trim()) case final int value when value <= max)
          value,
    ];
  }

  static Map<String, Object?>? _window(Object? raw, int minute) {
    if (raw is! String) return null;
    final Object? row;
    try {
      row = jsonDecode(raw);
    } on FormatException {
      return null;
    }
    if (row is! Map || row['source'] is! String) return null;
    final source = row['source'] as String;
    // Native sampling metadata is appended after the text evidence. A spoken
    // or subtitled line with the same label cannot replace the trailing row.
    final marker = source.lastIndexOf('\n$_sampleLabel');
    if (marker < 0 && !source.startsWith(_sampleLabel)) return null;
    final lines = source.substring(marker < 0 ? 0 : marker + 1).split('\n');
    final times = _numbers(lines.first, _sampleLabel, 1800000);
    if (times.isEmpty) return null;
    final stats = <String, Object?>{'minute': minute, 'selectedMs': times};
    const sizes = {'分镜页尺寸': 'pageSizes', '原轨显示尺寸': 'sourceSize'};
    const counts = {'候选采样数': 'candidateCount', '分镜候选段数': 'shotCount'};
    for (final line in lines.skip(1)) {
      final cut = line.indexOf('：');
      if (cut < 0 || line.length > 256) continue;
      final key = line.substring(0, cut);
      final value = line.substring(cut + 1).trim();
      if (key == '分镜分页（格数）') {
        final cells = _numbers(line, '分镜分页（格数）：', 128);
        if (cells.isNotEmpty) stats['pageCells'] = cells;
      } else if (counts.containsKey(key)) {
        final count = int.tryParse(value);
        if (count != null && count >= 0 && count <= 1000)
          stats[counts[key]!] = count;
      } else if (sizes.containsKey(key) &&
          RegExp(
            r'^\d{1,5}×\d{1,5}(?:, ?\d{1,5}×\d{1,5}){0,15}$',
          ).hasMatch(value)) {
        stats[sizes[key]!] = value;
      }
    }
    return stats;
  }

  static Future<List<Map<String, Object?>>> snapshot(AppDatabase db) async {
    return (await db.database).transaction((txn) async {
      final keys = await txn.query(
        'settings',
        columns: ['key'],
        where: 'key GLOB ?',
        whereArgs: ['${VideoRecords.titles}*'],
        orderBy: 'key DESC',
        limit: 2,
      );
      final result = <Map<String, Object?>>[];
      for (final item in keys) {
        final id = (item['key'] as String).split(':').last;
        // Use a key range so wildcard characters in restored IDs are literal.
        final prefix = '${VideoRecords.parts}$id:';
        final rows = await txn.query(
          'settings',
          columns: ['key', 'value'],
          where: 'key >= ? AND key < ?',
          whereArgs: ['${prefix}000000', '${prefix}000030'],
          orderBy: 'key',
          limit: 30,
        );
        final windows = <Map<String, Object?>>[];
        for (final row in rows) {
          final slot = (row['key'] as String).substring(prefix.length);
          final minute = int.tryParse(slot);
          if (minute == null) continue;
          final window = _window(row['value'], minute);
          if (window != null) windows.add(window);
        }
        if (windows.isNotEmpty) {
          result.add({
            'card': sha256.convert(utf8.encode(id)).toString().substring(0, 12),
            'windows': windows,
          });
        }
      }
      return result;
    });
  }
}
