import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'notification_activity.dart';

/// Shared by Dart event writes and archive copies. Android filters before
/// writing as well. Existing device history is never rewritten on startup.
abstract final class DeviceEventPrivacy {
  static final _sha256 = RegExp(r'^[0-9a-f]{64}$');
  static String _digest(String value) =>
      _sha256.hasMatch(value) ? value : sha256.convert(utf8.encode(value)).toString();

  static Map<String, Object?> forStorage(Map<String, Object?> row) {
    final source = row['source'];
    if (source == 'accessibility') {
      // Time and event type suffice for activity and load-shedding counts.
      return {...row, 'app_package': null, 'summary': null, 'metadata_json': '{}'};
    }
    if (source != 'notification') return row;

    final meta = NotificationActivity.metadata(row['metadata_json']);
    final raw = (meta['category'] ?? '').toString();
    final category = raw.isEmpty || raw == 'msg' || NotificationActivity.ignoredCategories.contains(raw)
        ? raw
        : 'other';
    final flags = <String, Object?>{
      'category': category,
      for (final key in const [
        'ongoing', 'foreground_service', 'group_summary', 'messaging_style',
      ])
        if (meta[key] == true) key: true,
    };
    if (meta['ongoing'] != true && meta['foreground_service'] != true &&
        meta['group_summary'] != true && !NotificationActivity.ignoredCategories.contains(category) &&
        NotificationActivity.communication(
          (row['app_package'] ?? '').toString(), category, meta['messaging_style'] == true,
        )) {
      // Legacy notifications used the summary itself for deduplication. Convert
      // only the detached copy, retaining already-computed native digests.
      final recorded = meta['message_digest'] ?? meta['content_digest'];
      final content = (recorded ?? row['summary'] ?? '').toString();
      if (content.trim().isNotEmpty) {
        flags['message_digest'] = recorded == null
            ? sha256.convert(utf8.encode(content)).toString()
            : _digest(content);
        final key = meta['notification_key_hash'];
        final id = meta['notification_id'];
        if (key != null) {
          if (key.toString().isNotEmpty) flags['notification_key_hash'] = _digest(key.toString());
        } else if (id is int) {
          flags['notification_id'] = id;
        } else if (id != null && id.toString().isNotEmpty) {
          flags['notification_key_hash'] = _digest(id.toString());
        }
        final at = meta['message_time'];
        if (at is num && at > 0) flags['message_time'] = at.toInt();
      }
    }
    return {...row, 'summary': null, 'metadata_json': jsonEncode(flags)};
  }
}
