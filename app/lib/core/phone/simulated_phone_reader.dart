import '../database/app_database.dart';
import 'phone_history_store.dart';
import 'simulated_phone_policy.dart';
import 'simulated_phone_repository.dart';

class SimulatedPhoneReadItem {
  const SimulatedPhoneReadItem({
    required this.handle,
    required this.section,
    required this.title,
    required this.body,
    required this.createdAt,
    this.source = '',
    this.facts = const {},
  });

  final String handle;
  final String section;
  final String title;
  final String body;
  final DateTime createdAt;
  final String source;
  final Map<String, Object?> facts;
}

/// Side-effect-free read adapter for the companion's simulated phone.
class SimulatedPhoneReader {
  SimulatedPhoneReader(this.db);

  final AppDatabase db;

  Future<List<SimulatedPhoneReadItem>> search(
    String query, {
    String section = 'all',
    String subject = 'all',
    String activity = 'all',
    String day = '',
    int limit = 6,
  }) async {
    if (!_validDay(day)) return const [];
    final snapshot = await SimulatedPhoneRepository(db).readOnlySnapshot();
    if (!snapshot.enabled) return const [];
    final normalizedSection = _normalizeSection(section);
    final needle = _semanticQuery(query);
    final archived = await _history(normalizedSection, day: day, needle: needle);
    final candidates = _items(snapshot, includeCart: normalizedSection == 'cart', archived: archived)
        .where(
          (item) =>
              normalizedSection == 'all' || item.section == normalizedSection,
        )
        .where((item) => day.isEmpty || item.facts['local_day'] == day)
        .where((item) => subject == 'all' || item.section != 'tarot' || item.facts['subject'] == subject)
        .where((item) => activity != 'writing' || const {'diary', 'note'}.contains(item.section))
        .toList(growable: false);
    final terms = _tokens(needle);
    final ranks = <String, int>{};
    final matched = <SimulatedPhoneReadItem>[];
    for (final item in candidates) {
      final title = item.title.toLowerCase();
      final text = '$title\n${item.body}\n${item.source}'.toLowerCase();
      var score = 0;
      if (needle.isNotEmpty) {
        if (title == needle) {
          score = 4000;
        } else if (title.contains(needle)) {
          score = 3000;
        } else if (text.contains(needle)) {
          score = 2000;
        } else {
          score = terms.where(text.contains).length;
          if (score == 0) continue;
        }
      }
      ranks[item.handle] = score;
      matched.add(item);
    }
    matched.sort((a, b) {
      final relevance = ranks[b.handle]!.compareTo(ranks[a.handle]!);
      return relevance != 0 ? relevance : b.createdAt.compareTo(a.createdAt);
    });
    return matched.take(limit.clamp(1, 12).toInt()).toList(growable: false);
  }

  Future<SimulatedPhoneReadItem?> read({
    String handle = '',
    String section = 'all',
    String query = '',
    String subject = 'all',
    String activity = 'all',
    String day = '',
  }) async {
    if (!_validDay(day)) return null;
    final normalizedHandle = handle.trim();
    if (normalizedHandle.isNotEmpty) {
      final snapshot = await SimulatedPhoneRepository(db).readOnlySnapshot();
      if (!snapshot.enabled) return null;
      final writing = RegExp(r'^phone:(diary|note):(.+)$').firstMatch(normalizedHandle);
      final archived = writing == null ? const <SimulatedPhoneEntry>[] :
          await _history(writing[1]!, day: day, id: writing[2]!);
      for (final item in _items(snapshot, includeCart: normalizedHandle.startsWith('phone:cart:'), archived: archived)) {
        if (item.handle == normalizedHandle &&
            (section == 'all' || item.section == section) &&
            (day.isEmpty || item.facts['local_day'] == day) &&
            (subject == 'all' || item.section != 'tarot' || item.facts['subject'] == subject)) return item;
      }
      return null;
    }
    final matches = await search(query, section: section, subject: subject, activity: activity, day: day, limit: 1);
    return matches.isEmpty ? null : matches.first;
  }

  static bool _validDay(String day) {
    if (day.isEmpty) return true;
    final parsed = DateTime.tryParse(day);
    return parsed != null && SimulatedPhonePolicy.localDay(parsed) == day;
  }

  Future<List<SimulatedPhoneEntry>> _history(String section, {
    required String day, String needle = '', String id = '',
  }) async {
    if (day.isEmpty && needle.isEmpty && id.isEmpty) return const [];
    final archived = <SimulatedPhoneEntry>[];
    for (final kind in PhoneHistoryStore.legacy.keys) {
      if (section != 'all' && section != kind) continue;
      final rows = await PhoneHistoryStore.lookup(await db.database,
          kind: kind, day: day, needle: needle, id: id);
      for (final row in rows) {
        try {
          archived.add(SimulatedPhoneEntry.fromJson(row));
        } on TypeError {
          continue;
        } on ArgumentError {
          continue;
        }
      }
    }
    return archived;
  }

  static List<SimulatedPhoneReadItem> _items(SimulatedPhoneSnapshot snapshot, {
    bool includeCart = false, List<SimulatedPhoneEntry> archived = const [],
  }) {
    final result = <SimulatedPhoneReadItem>[];
    final seen = <String>{};
    void addEntries(String section, Iterable<SimulatedPhoneEntry> entries) {
      for (final entry in entries) {
        final handle = 'phone:$section:${entry.id}';
        if (PhoneHistoryStore.legacy.containsKey(section) && !seen.add(handle)) continue;
        result.add(SimulatedPhoneReadItem(
          handle: handle,
          section: section,
          title: entry.title,
          body: section == 'tarot' ? [entry.body,
            if (entry.metadata['closing'] is String) '已有解读：${entry.metadata['closing']}'].join('\n') : entry.body,
          createdAt: entry.createdAt,
          source: entry.provenance,
          facts: {
            'record_source': entry.provenance, 'record_state': entry.state,
            'local_day': entry.localDay.isNotEmpty
                ? entry.localDay : SimulatedPhonePolicy.localDay(entry.createdAt),
            if (section == 'cart') ...{'fictional': true, 'purchased': false,
              'price_unit': 'virtual_token', 'real_item_or_capability': false},
            if (section == 'tarot') ...{'subject': entry.state, 'card_name': entry.title,
              'reversed': entry.metadata['reversed'] is bool ? entry.metadata['reversed'] : null,
              'card_index': entry.metadata['card_index'], 'new_draw_performed': false},
          },
        ));
      }
    }

    addEntries('diary', snapshot.diary);
    addEntries('note', snapshot.notes);
    for (final entry in archived) {
      addEntries(entry.kind, [entry]);
    }
    addEntries('mood', snapshot.moods);
    addEntries('wish', snapshot.wishes);
    addEntries(
      'wish',
      snapshot.completedWishes,
    );
    addEntries('wish', snapshot.archivedWishes);
    if (includeCart) addEntries('cart', snapshot.cart);
    final tarotSelf = snapshot.tarotSelf;
    final tarotUser = snapshot.tarotUser;
    if (tarotSelf != null) addEntries('tarot', [tarotSelf]);
    if (tarotUser != null) addEntries('tarot', [tarotUser]);
    for (final item in snapshot.albumItems) {
      if (!item.isVisible) continue;
      result.add(SimulatedPhoneReadItem(
        handle: 'phone:album:${item.id}',
        section: 'album',
        title: item.title,
        body: '${item.summary}\n收藏理由：${item.reason}'.trim(),
        createdAt: item.savedAt ?? item.createdAt,
        source: item.sourceDomain,
        facts: {'source_kind': item.sourceKind, 'lifecycle': item.lifecycle,
          'saved_at': item.savedAt?.millisecondsSinceEpoch,
          'tag_keys': item.tags,
          'description_kind': item.sourceKind == 'generated_illustration' ? 'creation_intent' : 'saved_summary',
          'original_available': item.hasOriginal, 'image_reobserved': false},
      ));
    }
    for (final item in snapshot.browserVisits) {
      result.add(SimulatedPhoneReadItem(
        handle: 'phone:browser:${item.id}',
        section: 'browser',
        title: item.title,
        body: <String>[
          if (item.searchQuery.isNotEmpty) '搜索：${item.searchQuery}',
          item.summary,
          if (item.readAt != null)
            '原网页读取时间：${item.readAt!.toLocal().toIso8601String()}',
          if (item.isLegacyUnverified) '旧版搜索片段，未重新读取原网页。',
        ].where((value) => value.trim().isNotEmpty).join('\n'),
        createdAt: item.discoveredAt,
        source: '${item.domain} ${item.url}'.trim(),
        facts: {'origin': item.origin, 'search_query': item.searchQuery,
          'action_run_id': item.actionRunId, 'read_state': item.readState,
          'read_at': item.readAt?.millisecondsSinceEpoch,
          'self_search_evidence': const {'autonomous', 'agent_tool', 'user_turn'}.contains(item.origin) &&
              item.actionRunId.isNotEmpty && item.searchQuery.isNotEmpty,
          'new_search_performed': false},
      ));
    }
    return result;
  }

  static String _normalizeSection(String value) {
    final normalized = value.trim().toLowerCase();
    const allowed = <String>{
      'all',
      'diary',
      'note',
      'mood',
      'wish',
      'cart',
      'tarot',
      'album',
      'browser',
    };
    return allowed.contains(normalized) ? normalized : 'all';
  }

  static Set<String> _tokens(String value) {
    final compact = value.replaceAll(RegExp(r'\s+'), '');
    if (compact.length <= 1) return {compact};
    return {
      for (var index = 0; index < compact.length - 1; index++)
        compact.substring(index, index + 2),
    };
  }

  static String _semanticQuery(String value) => value
      .trim()
      .toLowerCase()
      .replaceAll(
        RegExp(
          r'(麻烦|请你|帮我|给我|查一下|搜一下|找一下|检索一下|看一下|看看|'
          r'读一下|打开|查手机|你的手机|你手机|自己手机|手机里的|手机里|'
          r'日记|随笔|便签|心情|愿望|购物车|塔罗|浏览器|相册|里的|里面|'
          r'有没有|是否有|内容|记录)',
        ),
        '',
      )
      .replaceAll(RegExp(r'[\s，。！？、,.!?]+'), '');
}
