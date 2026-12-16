import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

/// The server's shared weekly pool. A failed lookup never means "zero left".
class MPlanQuota {
  const MPlanQuota._(this.status, this.usedPercent, this.resetsAt, this.observedAt);

  static final _endpoint = Uri.https('api.minimax.cn', '/backend/account/token_plan/remains_percent');
  static const timeout = Duration(seconds: 3);
  static const _ttl = Duration(minutes: 1);
  static const _failureBackoff = Duration(seconds: 15);
  static final _entries = <String, _QuotaEntry>{};
  static String _key(String key) => sha256.convert(utf8.encode(key.trim())).toString();

  final int status;
  final double? usedPercent;
  final DateTime? resetsAt;
  final DateTime observedAt;

  bool get unlimited => status == 3;
  bool get exhausted => status == 2;
  bool get fresh => _freshAt(DateTime.now());
  bool _freshAt(DateTime now) => !now.isBefore(observedAt) &&
      now.difference(observedAt) < _ttl &&
      (resetsAt == null || now.isBefore(resetsAt!));
  double? get remainingPercent => exhausted ? 0.0 :
      unlimited || usedPercent == null ? null : 100.0 - usedPercent!;

  static MPlanQuota? parse(Object? response, {DateTime? now}) {
    if (response is! Map) return null;
    final meta = response['base_resp'];
    if (meta != null && (meta is! Map || meta['status_code'] != 0)) return null;
    final rows = response['model_remains'];
    if (rows is! List) return null;
    final general = rows.whereType<Map>().where((row) => row['model_name'] == 'general').firstOrNull;
    if (general == null) return null;
    final status = int.tryParse('${general['current_weekly_status']}');
    if (status == null || status < 1 || status > 3) return null;
    final at = (now ?? DateTime.now()).toUtc();
    final raw = general['current_weekly_used_percent']?.toString().trim() ?? '';
    final used = double.tryParse(raw.endsWith('%') ? raw.substring(0, raw.length - 1) : raw);
    final valid = used != null && used.isFinite && used >= 0 && used <= 100;
    if (status == 1 && !valid) return null;
    final end = int.tryParse('${general['weekly_end_time']}');
    final remaining = int.tryParse('${general['weekly_remains_time']}');
    DateTime? reset;
    if (end != null && end > 0 && end <= 8640000000000000) {
      reset = DateTime.fromMillisecondsSinceEpoch(end, isUtc: true);
    } else if (remaining != null && remaining > 0 && remaining <= const Duration(days: 8).inMilliseconds) {
      reset = at.add(Duration(milliseconds: remaining));
    }
    if (status != 3 && reset != null && !at.isBefore(reset)) return null;
    return MPlanQuota._(status, valid ? used : null, status == 3 ? null : reset, at);
  }

  static MPlanQuota? cached(String apiKey) {
    final value = _entries[_key(apiKey)]?.quota;
    return value != null && value.fresh ? value : null;
  }

  /// Removing the whole entry detaches any old response already in flight.
  static void invalidate(String apiKey) => _entries.remove(_key(apiKey));

  static Future<MPlanQuota?> read(String apiKey, {
    bool refresh = false,
    http.Client Function()? clientFactory,
  }) {
    final key = apiKey.trim();
    if (key.isEmpty) return Future.value(null);
    final id = _key(key);
    if (!_entries.containsKey(id) && _entries.length >= 8) {
      _entries.remove(_entries.keys.first);
    }
    final entry = _entries.putIfAbsent(id, _QuotaEntry.new);
    final pending = entry.pending;
    if (pending != null) return pending;
    final date = DateTime.now().toUtc();
    if (!refresh && entry.quota?._freshAt(date) == true) return Future.value(entry.quota);
    final lastFailure = entry.failedAt;
    if (!refresh && lastFailure != null && !date.isBefore(lastFailure) &&
        date.difference(lastFailure) < _failureBackoff) return Future.value(null);
    return entry.pending = _fetch(key, clientFactory).then((value) {
      entry.quota = value;
      entry.failedAt = value == null ? DateTime.now().toUtc() : null;
      return value;
    }).whenComplete(() { entry.pending = null; });
  }

  static Future<MPlanQuota?> _fetch(String apiKey, http.Client Function()? factory) async {
    http.Client? client;
    try {
      client = factory?.call() ?? http.Client();
      final request = http.Request('GET', _endpoint)
        ..followRedirects = false
        ..headers['Authorization'] = 'Bearer $apiKey';
      final response = await client.send(request)
          .then(http.Response.fromStream).timeout(timeout);
      if (response.statusCode != 200) return null;
      return parse(jsonDecode(utf8.decode(response.bodyBytes)));
    } catch (_) {
      return null;
    } finally {
      client?.close();
    }
  }
}

class _QuotaEntry {
  MPlanQuota? quota;
  DateTime? failedAt;
  Future<MPlanQuota?>? pending;
}
