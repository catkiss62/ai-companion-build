import 'package:sqflite/sqflite.dart';

import '../models/memory_item.dart';
import '../models/thought.dart';
import 'memory_revision.dart';
import 'self_understanding_policy.dart';

/// Bounded entity/time grounding for durable memories.
///
/// This is deliberately smaller than a knowledge graph. Structured keys keep
/// actor, object and ownership attached to a fact, while [lastEvidenceAt]
/// remains the authority for when an ongoing state was last confirmed.
class MemoryGroundingPolicy {
  const MemoryGroundingPolicy._();

  static const Set<String> actorKeys = <String>{
    'user',
    'ai',
    'shared',
    'external',
    'unknown',
  };
  static const Set<String> ownerKeys = actorKeys;
  static const Set<String> temporalScopes = <String>{
    'stable',
    'ongoing',
    'event',
    'scheduled',
    'unknown',
  };

  static final RegExp _ongoingLanguage = RegExp(
    r'(正在|还在|继续|当前在|目前在|眼下在|最近在|着手|调试中|制作中|开发中|等待中)',
    caseSensitive: false,
  );
  static final RegExp _scheduledLanguage = RegExp(
    r'(计划|准备|打算|预计|约定|明天|今晚|稍后|晚点|之后会)',
    caseSensitive: false,
  );

  static String normalizeEntityKey(
    String? value, {
    String fallback = 'unknown',
  }) {
    final normalized = (value ?? '')
        .trim()
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9._/-]'), '');
    if (normalized.isEmpty) return fallback;
    return normalized.length <= 80 ? normalized : normalized.substring(0, 80);
  }

  static String normalizeActor(String? value) {
    final normalized = normalizeEntityKey(value);
    return actorKeys.contains(normalized) ? normalized : 'unknown';
  }

  static String normalizeOwner(String? value) {
    final normalized = normalizeEntityKey(value);
    return ownerKeys.contains(normalized) ? normalized : 'unknown';
  }

  static String normalizeTemporalScope(String? value) {
    final normalized = normalizeEntityKey(value);
    return temporalScopes.contains(normalized) ? normalized : 'unknown';
  }

  static String effectiveTemporalScope(MemoryItem item) {
    final stored = normalizeTemporalScope(item.temporalScope);
    // A date can locate evidence for an inference, never confirm it.
    if (item.semanticType == 'inference' && (stored == 'stable' || stored == 'unknown')) {
      return 'unknown';
    }
    if (stored != 'unknown') return stored;
    if (item.isSharedExperience) return 'event';
    if (_ongoingLanguage.hasMatch(item.content)) return 'ongoing';
    if (_scheduledLanguage.hasMatch(item.content)) return 'scheduled';
    if (item.kind == 'user_profile' ||
        item.kind == 'preference' ||
        item.kind == 'ai_self') {
      return 'stable';
    }
    return 'unknown';
  }

  static String effectiveActor(MemoryItem item) {
    final stored = normalizeActor(item.actorKey);
    if (stored != 'unknown') return stored;
    final content = item.content.trim();
    if (content.startsWith('用户')) return 'user';
    if (content.startsWith('AI') || content.startsWith('小鲸鱼')) return 'ai';
    if (item.isSharedExperience) return 'shared';
    return 'unknown';
  }

  static String effectiveOwner(MemoryItem item) {
    final stored = normalizeOwner(item.ownerKey);
    if (stored != 'unknown') return stored;
    final content = item.content;
    if (RegExp(r'(AI|小鲸鱼|她)\s*的.{0,18}(模型|立绘|呆毛|耳鳍|尾巴|形象)',
            caseSensitive: false)
        .hasMatch(content)) {
      return 'ai';
    }
    if (RegExp(r'用户的.{0,18}(设备|手机|平板|电脑|账号|偏好|习惯)')
        .hasMatch(content)) {
      return 'user';
    }
    return 'unknown';
  }

  static String formatForPrompt(
    MemoryItem item, {
    DateTime? now,
  }) {
    final instant = now ?? DateTime.now();
    final revision = item.isHistorical
        ? switch (item.supersessionReason) {
            'correction' => 'superseded=correction; 这是已纠正的旧说法，只证明曾这样记过，不证明过去成立，禁止作为当前事实',
            'change' => 'superseded=change; 事实后来改变，只能按过去的限定时间理解，禁止作为当前事实',
            'confirmation' => 'superseded=confirmation; 这是后来得到确认或澄清的旧推断，不证明旧推断过去已成立',
            _ => 'superseded=unknown; 旧版本已失效，替代原因未知，不能推断过去成立或作为当前事实',
          }
        : item.revisionOf.isNotEmpty && item.semanticType != 'inference'
            ? 'revision_of=${item.revisionOf}; 当前有效修订优先于来源原话和旧摘要中的冲突说法'
            : '';
    final observation = SelfUnderstandingPolicy.isExpressionObservation(item);
    final scope = observation ? 'observation' : effectiveTemporalScope(item);
    final actor = effectiveActor(item);
    final owner = effectiveOwner(item);
    final relation = normalizeEntityKey(item.relationKey, fallback: 'unspecified');
    final object = normalizeEntityKey(item.objectKey, fallback: 'unspecified');
    final entity = <String>[
      'actor=$actor',
      if (relation != 'unspecified') 'relation=$relation',
      if (object != 'unspecified') 'object=$object',
      if (owner != 'unknown') 'owner=$owner',
    ].join('; ');

    final tentative = item.semanticType == 'inference';
    final lifecycle = switch (item.factState) {
      _ when tentative && observation =>
        'fact_state=unconfirmed; 只描述过去情境中的表达，可修订，不要求本轮重演',
      _ when tentative => 'fact_state=unconfirmed',
      _ when item.isHistorical => 'fact_state=superseded',
      'completed' =>
        'fact_state=completed; 已完成，只能作为历史或共同经历，不得继续当作待办',
      'cancelled' =>
        'fact_state=cancelled; 已取消，不得继续追问或描述为已完成',
      'stable' => observation ? 'fact_state=observed_tendency; 只描述过去情境中的表达，可修订，不要求本轮重演' : 'fact_state=stable',
      'ongoing' => 'fact_state=last_known_ongoing; current_status=unknown',
      _ => 'fact_state=unknown',
    };
    final evidenceAge = item.evidenceTimeKnown
        ? _evidenceAge(item.lastEvidenceAt, instant)
        : 'source_time_unknown; 旧记录未保存可证来源事件时间，不以存储时间推断“最近/刚才”';
    final temporal = switch ((item.factState, scope)) {
      _ when tentative =>
        'inference; $evidenceAge; current_status=unknown; 仅为推断，证据时间不代表用户已确认',
      _ when item.isHistorical => 'superseded; $evidenceAge; 不是当前依据',
      ('completed', _) =>
        'historical_completed; $evidenceAge',
      ('cancelled', _) =>
        'historical_cancelled; $evidenceAge',
      (_, 'ongoing') =>
        'last_known_ongoing; $evidenceAge; current_status=unknown; 禁止改写成“现在/刚才仍在做”',
      (_, 'scheduled') =>
        'last_known_plan; $evidenceAge; current_status=unknown; 计划不等于已经执行',
      (_, 'event') =>
        'historical_event; $evidenceAge',
      (_, 'observation') => 'contextual_self_observation; $evidenceAge; 不是固定人格或每轮说话顺序',
      (_, 'stable') =>
        'stable_fact; ${item.evidenceTimeKnown ? 'last_confirmed=${_date(item.lastEvidenceAt)}' : evidenceAge}',
      _ =>
        'time_unknown; $evidenceAge; 不得猜测当前状态',
    };
    return '[MEMORY_GROUNDING $entity; ${revision.isEmpty ? '' : '$revision; '}lifecycle=$lifecycle; '
        'attention=${item.attentionState}; recall=${item.recallPolicy}; '
        'temporal=$temporal; ${MemorySourceContext.format(item.sourceContextJson)}] ${item.content}';
  }

  static String threadTemporalNote(DateTime updatedAt, {DateTime? now}) =>
      '[THREAD_GROUNDING unresolved_only=true; ${_evidenceAge(updatedAt, now ?? DateTime.now())}; '
      '未结束只表示值得以后承接，不证明正文中的“正在/当前”此刻仍成立]';

  static String summaryTemporalNote(
    DateTime fromAt,
    DateTime toAt, {
    DateTime? now,
  }) =>
      '[SUMMARY_GROUNDING historical_range=${_date(fromAt)}..${_date(toAt)}; '
      '${_evidenceAge(toAt, now ?? DateTime.now())}; 摘要中的“正在/当前”只属于该历史区间]';

  static String recalledThoughtText(MemoryItem item, {DateTime? now}) {
    final instant = now ?? DateTime.now();
    if (SelfUnderstandingPolicy.isExpressionObservation(item)) {
      final qualifier = item.semanticType == 'inference' ? '未证实的推断，' : '';
      return '想起过去特定情境里的表达观察：${item.content}。这是${qualifier}可修订的旧理解，不要求本轮采用同一句式或态度，也不证明永久性格。';
    }
    if (item.semanticType == 'inference') {
      final when = item.evidenceTimeKnown ? _date(item.lastEvidenceAt) : '未知';
      return '想起一条未证实的推断（依据时间：$when，当前情况未知）：${item.content}';
    }
    final scope = effectiveTemporalScope(item);
    final stateBoundary = scope == 'ongoing' || scope == 'scheduled'
        ? '；这是当时最后确认的状态，当前是否仍在继续未知'
        : '';
    final when = item.evidenceTimeKnown
        ? '在 ${_date(item.lastEvidenceAt)}（${_humanAge(item.lastEvidenceAt, instant)}）留下的'
        : '来源事件时间未知的';
    return '我现在想起一条${when}长期记忆$stateBoundary：'
        '${item.content}';
  }

  // The selected thought and day-sized projections must use the same evidence
  // clock. Decay, merging and resurfacing all change updated_at. A replacement
  // message newer than the last valid evidence cannot refresh an older fact.
  static const _chatFallback = '''
    CASE WHEN thoughts.last_fed_at BETWEEN 1 AND evidence_clock.now_ms
           THEN thoughts.last_fed_at
         WHEN thoughts.born_at BETWEEN 1 AND evidence_clock.now_ms
           THEN thoughts.born_at END''';

  // Sources may carry @revision and |style suffixes. The correlated lookup
  // uses only the indexed message id, never the body or attachments.
  static const chatEvidenceTimeSql = '''
    coalesce((SELECT m.created_at FROM messages m
      WHERE instr(thoughts.source, ':') > 0
        AND m.id = substr(thoughts.source, instr(thoughts.source, ':') + 1,
          instr(replace(thoughts.source, '|', '@') || '@', '@') - instr(thoughts.source, ':') - 1)
        AND m.role IN ('user', 'assistant')
        AND m.created_at BETWEEN 1 AND coalesce($_chatFallback, evidence_clock.now_ms)
    ), $_chatFallback)''';

  static Future<String> selectedThoughtTemporalNote(
    DatabaseExecutor db,
    CompanionThought thought, {
    required DateTime now,
    DateTime? memoryTime,
    DateTime? gameOutcomeTime,
  }) async {
    final origin = thought.provenance;
    DateTime? at = gameOutcomeTime ??
        (origin == ThoughtProvenance.memory ? memoryTime : thought.updatedAt);
    var historical = false;
    if (origin == ThoughtProvenance.realUserMessage && gameOutcomeTime == null) {
      final row = (await db.rawQuery('''
        SELECT $chatEvidenceTimeSql AS evidence_at
        FROM (SELECT ? AS source, ? AS last_fed_at, ? AS born_at) AS thoughts
        CROSS JOIN (SELECT ? AS now_ms) AS evidence_clock
      ''', [
        thought.source.trim(), thought.lastFedAt?.millisecondsSinceEpoch,
        thought.bornAt.millisecondsSinceEpoch, now.millisecondsSinceEpoch,
      ])).single;
      final stamp = row['evidence_at'];
      at = stamp is int ? DateTime.fromMillisecondsSinceEpoch(stamp) : null;
      historical = at == null ||
          now.difference(at) >= const Duration(hours: 1) ||
          (thought.lastResurfacedAt != null && !thought.lastResurfacedAt!.isBefore(at));
    }
    return thoughtTemporalNote(
      provenance: origin.key,
      sourceTime: at,
      now: now,
      historical: historical,
    );
  }

  static String thoughtTemporalNote({
    required String provenance,
    required DateTime? sourceTime,
    DateTime? now,
    bool historical = false,
  }) {
    final memoryBoundary = provenance == 'memory'
        ? '; memory_recall=true; 想起发生在现在不代表被想起的事件发生在刚才'
        : historical
            ? '; 旧念头只作往事回味，以后续进展为准。不能仅凭它认定仍有欠约或继续催问'
            : '';
    final age = sourceTime == null
        ? 'last_evidence=unknown'
        : _evidenceAge(sourceTime, now ?? DateTime.now());
    return '[THOUGHT_GROUNDING provenance=$provenance; $age$memoryBoundary]';
  }

  static String _evidenceAge(DateTime source, DateTime now) {
    final safeNow = now.isBefore(source) ? source : now;
    final minutes = safeNow.difference(source).inMinutes;
    final age = minutes < 60
        ? 'age_minutes=$minutes'
        : minutes < 48 * 60
            ? 'age_hours=${(minutes / 60).floor()}'
            : 'age_days=${(minutes / 1440).floor()}';
    return 'last_evidence=${_date(source)}; $age';
  }

  static String _date(DateTime value) {
    final local = value.toLocal();
    String two(int number) => number.toString().padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)} '
        '${two(local.hour)}:${two(local.minute)}';
  }

  static String _humanAge(DateTime source, DateTime now) {
    final minutes = (now.isBefore(source) ? source : now)
        .difference(source)
        .inMinutes;
    if (minutes < 60) return '约 $minutes 分钟前';
    if (minutes < 48 * 60) return '约 ${minutes ~/ 60} 小时前';
    return '约 ${minutes ~/ 1440} 天前';
  }
}
