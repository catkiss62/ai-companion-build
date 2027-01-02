import '../database/app_database.dart';
import 'phone_history_store.dart';
import 'phone_history_request.dart';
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

enum PhoneReadFailure { outsideScope, disabled, changed }

/// Side-effect-free read adapter for the companion's simulated phone.
class SimulatedPhoneReader {
  SimulatedPhoneReader(this.db, {this.guard});

  final PhoneReadGuard? guard;

  final AppDatabase db;

  Future<List<SimulatedPhoneReadItem>> search(
    String query, {
    String section = 'all',
    String subject = 'all',
    String activity = 'all',
    String day = '',
    int limit = 6,
    PhoneReadScope scope = PhoneReadScope.unrestricted,
    void Function(PhoneReadFailure)? onUnavailable,
  }) async {
    if (!_validDay(day)) return const [];
    final needle = _semanticQuery(query);
    final candidates = await _collect(scope, section, day, subject, activity, onUnavailable, needle: needle);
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
    PhoneReadScope scope = PhoneReadScope.unrestricted,
    void Function(PhoneReadFailure)? onUnavailable,
  }) async {
    if (!_validDay(day)) return null;
    final target = handle.trim();
    final kind = target.isEmpty ? section : target.split(':').elementAtOrNull(1);
    if (scope.directoryOnly.contains(kind) || scope.blocks('phone.read')) {
      onUnavailable?.call(PhoneReadFailure.outsideScope);
      return null;
    }
    if (target.isNotEmpty) {
      final matches = await _collect(scope, section, day, subject, activity, onUnavailable, handle: target);
      return matches.firstOrNull;
    }
    final matches = await search(query, section: section, subject: subject,
        activity: activity, day: day, limit: 1, scope: scope, onUnavailable: onUnavailable);
    final first = matches.firstOrNull;
    return scope.directoryOnly.contains(first?.section) ? null : first;
  }

  // Resolve the owner-approved sections before opening the phone or archive.
  // A handle can narrow a request, never replace its section or widen a search.
  Future<List<SimulatedPhoneReadItem>> _collect(PhoneReadScope scope,
      String section, String day, String subject, String activity,
      void Function(PhoneReadFailure)? onUnavailable,
      {String needle = '', String handle = ''}) async {
    final kind = section.trim().toLowerCase();
    final target = RegExp(r'^phone:([a-z]+):(.+)$').firstMatch(handle);
    final selected = <String>{
      for (final entry in scope.sections)
        if (!scope.countsOnly.contains(entry) &&
            (kind == 'all' || kind == entry) &&
            (handle.isEmpty || target?[1] == entry) &&
            (activity != 'writing' || PhoneHistoryStore.legacy.containsKey(entry)) &&
            (entry != 'cart' || kind == 'cart' || target?[1] == 'cart'))
          entry,
    };
    if (selected.isEmpty) {
      onUnavailable?.call(PhoneReadFailure.outsideScope);
      return const [];
    }
    final repository = SimulatedPhoneRepository(db);
    final current = guard ?? await repository.readGuard();
    final snapshot = await repository.readOnlySnapshot(sections: selected);
    if (!snapshot.enabled) {
      onUnavailable?.call(PhoneReadFailure.disabled);
      return const [];
    }
    final archived = await _history(selected, directoryOnly: scope.directoryOnly, day: day, needle: needle, id: target?[2] ?? '', current: current);
    if (!await current()) {
      onUnavailable?.call(PhoneReadFailure.changed);
      return const [];
    }
    return _items(snapshot, includeCart: selected.contains('cart'), archived: archived)
        .where((item) => selected.contains(item.section) &&
            (handle.isEmpty || item.handle == handle) &&
            (day.isEmpty || item.facts['local_day'] == day) &&
            (subject == 'all' || item.section != 'tarot' || item.facts['subject'] == subject))
        // Directory access covers titles and dates, including for search
        // ranking. Never let a hidden body match a keyword or reach a tool.
        .map((item) => scope.directoryOnly.contains(item.section)
            ? SimulatedPhoneReadItem(handle: item.handle, section: item.section,
                title: item.title, createdAt: item.createdAt, body: '')
            : item)
        .toList(growable: false);
  }

  static bool _validDay(String day) {
    if (day.isEmpty) return true;
    final parsed = DateTime.tryParse(day);
    return parsed != null && SimulatedPhonePolicy.localDay(parsed) == day;
  }

  Future<List<SimulatedPhoneEntry>> _history(Set<String> sections, {
    required Set<String> directoryOnly, required Future<bool> Function() current, required String day, String needle = '', String id = '',
  }) async {
    if (day.isEmpty && needle.isEmpty && id.isEmpty) return const [];
    final archived = <SimulatedPhoneEntry>[];
    for (final kind in PhoneHistoryStore.legacy.keys) {
      if (!sections.contains(kind)) continue;
      if (!await current()) break;
      final rows = await PhoneHistoryStore.lookup(await db.database,
          kind: kind, day: day, needle: needle, id: id, directoryOnly: directoryOnly.contains(kind));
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
