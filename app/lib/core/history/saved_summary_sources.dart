import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:sqflite/sqflite.dart';

import '../database/conversation_source_store.dart';

/// Only for the explicit, read-only history tool. A persisted summary indexes
/// exact utterances. Its old ingestion order and the job that once paired them
/// are not, by themselves, evidence that the utterances changed. Background
/// writes and the eventual reply commit still check strict live capabilities.
abstract final class SavedSummarySources {
  static Future<List<ConversationSourceMaterial>?> read(
      DatabaseExecutor tx, Map<String, Object?> summary) async {
    final raw = summary['source_manifest_json'] as String? ?? '';
    final batch = summary['source_batch_hash'] as String? ?? '';
    if (raw.isEmpty || (batch.isNotEmpty &&
        sha256.convert(utf8.encode(raw)).toString() != batch)) return null;
    final refs = <String, QualifiedConversationSource>{};
    final ids = <String>{};
    try {
      final items = jsonDecode(raw);
      if (items is! List || items.isEmpty || items.length > 36) return null;
      for (final item in items) {
        final ref = QualifiedConversationSource.fromJson(item);
        if (ref == null || !ref.mayGrow || ref.stamp.ingestSeq <= 0 ||
            refs.containsKey(ref.stamp.id)) return null;
        refs[ref.stamp.id] = ref;
        ids.add(ref.stamp.id);
        if (ref.userMessageId != null) ids.add(ref.userMessageId!);
        if (ref.assistantMessageId != null) ids.add(ref.assistantMessageId!);
      }
    } on FormatException {
      return null;
    } on ArgumentError {
      return null;
    }
    final links = await tx.query('derived_source_links',
        where: "owner_kind='summary' AND owner_id=?", whereArgs: [summary['id']]);
    final linked = <String>{};
    for (final link in links) {
      final ref = refs[link['source_id']];
      if (ref == null || link['valid'] != 1 ||
          link['source_revision'] != ref.stamp.revision ||
          link['source_hash'] != ref.stamp.contentHash ||
          link['dependency_role'] != '${ref.stamp.role}_basis' ||
          !linked.add(ref.stamp.id)) return null;
    }
    if (links.isNotEmpty && linked.length != refs.length) return null;

    // A peer outside the manifest verifies the relationship only. Never
    // append it to a batch, even when it is still the current reply.
    final rows = await ConversationSourceStore.materialsById(tx, ids, transcriptOnly: true);
    final live = {for (final row in rows) row.message.id: row};
    final result = <ConversationSourceMaterial>[];
    for (final old in refs.values) {
      final before = old.stamp;
      final material = live[before.id];
      if (material == null) return null;
      final current = material.source;
      final after = current.stamp;
      if (!current.mayGrow || after.ingestSeq <= 0 ||
          before.role != after.role || before.revision != after.revision ||
          before.observedAt != after.observedAt || before.contentHash != after.contentHash ||
          old.userMessageId != current.userMessageId ||
          old.assistantMessageId != current.assistantMessageId) return null;
      final expiredJob = old.reason == 'durable_pair' && current.reason == 'legacy_pair';
      if (old.reason != current.reason && !expiredJob) return null;

      if (old.eligibilityToken != current.eligibilityToken ||
          before.ingestSeq != after.ingestSeq) {
        // No fallback for unsigned legacy rows or partially linked batches.
        if (batch.isEmpty || !linked.contains(before.id)) return null;
        if (old.reason == 'durable_pair' || old.reason == 'legacy_pair') {
          final user = live[old.userMessageId]?.source;
          final assistant = live[old.assistantMessageId]?.source;
          if (user == null || assistant == null || !user.isOrdinary || !assistant.isOrdinary ||
              user.stamp.role != 'user' || assistant.stamp.role != 'assistant' ||
              user.assistantMessageId != assistant.stamp.id ||
              assistant.userMessageId != user.stamp.id) return null;
        } else if (old.reason != 'standalone_proactive' && old.reason != 'legacy_unmarked') {
          return null;
        }
      }
      result.add(material);
    }
    return result;
  }
}
