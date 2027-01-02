import 'diary_sources.dart';
import '../ai/first_channel_model.dart';
import '../illustration/illustration_job.dart';
import '../illustration/illustration_worker.dart';
import '../storage/secure_config.dart';
import '../wishes/wish_store.dart';
import '../mood/mood_service.dart';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart' show DatabaseExecutor;

import '../database/app_database.dart';
import '../database/brain_work_fence.dart';
import '../models/desire_state.dart';
import '../models/daily_continuity.dart';
import '../models/companion_album.dart';
import '../models/message_attachment.dart';
import '../storage/companion_album_storage.dart';
import '../storage/generated_image_library.dart';
import '../storage/media_blob_storage.dart';
import '../storage/message_attachment_storage.dart';
import '../storage/shared_media_lock.dart';
import '../models/emotion_episode.dart';
import 'simulated_cart_generator.dart';
import 'phone_history_store.dart';
import 'simulated_diary_generator.dart';
import 'simulated_note_generator.dart';
import 'simulated_phone_policy.dart';
import 'simulated_phone_reflection_generator.dart';
import 'tarot_catalog.dart';

class SimulatedPhoneEntry {
  const SimulatedPhoneEntry({
    required this.id,
    required this.kind,
    required this.title,
    required this.body,
    required this.localDay,
    required this.createdAt,
    required this.provenance,
    this.state = 'active',
    this.metadata = const {},
  });

  final String id;
  final String kind;
  final String title;
  final String body;
  final String localDay;
  final DateTime createdAt;
  final String provenance;
  final String state;
  final Map<String, Object?> metadata;

  SimulatedPhoneEntry copyWith({
    String? state,
    String? title,
    String? body,
    Map<String, Object?>? metadata,
  }) =>
      SimulatedPhoneEntry(
        id: id,
        kind: kind,
        title: title ?? this.title,
        body: body ?? this.body,
        localDay: localDay,
        createdAt: createdAt,
        provenance: provenance,
        state: state ?? this.state,
        metadata: metadata ?? this.metadata,
      );

  Map<String, Object?> toJson() => {
        'id': id,
        'kind': kind,
        'title': title,
        'body': body,
        'local_day': localDay,
        'created_at': createdAt.millisecondsSinceEpoch,
        'provenance': provenance,
        'state': state,
        'metadata': metadata,
      };

  factory SimulatedPhoneEntry.fromJson(Map<String, Object?> json) =>
      SimulatedPhoneEntry(
        id: json['id'] as String? ?? '',
        kind: json['kind'] as String? ?? '',
        title: json['title'] as String? ?? '',
        body: json['body'] as String? ?? '',
        localDay: json['local_day'] as String? ?? '',
        createdAt: DateTime.fromMillisecondsSinceEpoch(
          (json['created_at'] as num?)?.toInt() ?? 0,
        ),
        provenance: json['provenance'] as String? ?? 'local_projection',
        state: json['state'] as String? ?? 'active',
        metadata: Map<String, Object?>.from(
          json['metadata'] as Map? ?? const {},
        ),
      );
}

class SimulatedPhoneSnapshot {
  const SimulatedPhoneSnapshot({
    required this.enabled,
    required this.diary,
    required this.notes,
    required this.moods,
    required this.wishes,
    required this.completedWishes,
    this.archivedWishes = const [],
    required this.cart,
    required this.tarotSelf,
    required this.tarotUser,
    required this.albumItems,
    required this.browserVisits,
    required this.albumUnread,
    required this.notesUnread,
    required this.wishesUnread,
    required this.diaryUnread,
  });

  final bool enabled;
  final List<SimulatedPhoneEntry> diary;
  final List<SimulatedPhoneEntry> notes;
  final List<SimulatedPhoneEntry> moods;
  final List<SimulatedPhoneEntry> wishes;
  final List<SimulatedPhoneEntry> completedWishes;
  final List<SimulatedPhoneEntry> archivedWishes;
  final List<SimulatedPhoneEntry> cart;
  final SimulatedPhoneEntry? tarotSelf;
  final SimulatedPhoneEntry? tarotUser;
  final List<CompanionAlbumItem> albumItems;
  final List<CompanionBrowserVisit> browserVisits;
  final int albumUnread;
  final int notesUnread;
  final int wishesUnread;
  final int diaryUnread;
}

typedef PhoneReadGuard = Future<bool> Function([DatabaseExecutor? txn]);

/// A privacy boundary and local projection store for the simulated phone.
///
/// Reading the phone never creates Perception, Thought, Memory, Emotion or
/// chat-prompt input. Only bounded summaries already approved for presentation
/// are projected into this private UI store. The master switch blocks every
/// producer except the deterministic daily tarot pair.
class SimulatedPhoneRepository {
  SimulatedPhoneRepository(
    this.db, {
    SimulatedCartGenerator? cartGenerator,
    SimulatedDiaryGenerator? diaryGenerator,
    SimulatedNoteGenerator? noteGenerator,
    SimulatedPhoneReflectionGenerator? reflectionGenerator,
    int Function(int upperBound)? noteIndexPicker,
  })  : _cartGenerator =
            cartGenerator ?? DeepSeekSimulatedCartGenerator(modelLoader: () => FirstChannelModel.read(db)),
        _diaryGenerator =
            diaryGenerator ?? DeepSeekSimulatedDiaryGenerator(modelLoader: () => FirstChannelModel.read(db)),
        _noteGenerator = noteGenerator ?? DeepSeekSimulatedNoteGenerator(modelLoader: () => FirstChannelModel.read(db)),
        _reflectionGenerator =
            reflectionGenerator ?? SimulatedPhoneReflectionGenerator(modelLoader: () => FirstChannelModel.read(db)),
        _noteIndexPicker = noteIndexPicker ?? Random.secure().nextInt;

  final AppDatabase db;
  late final CompanionAlbumStorage albumStorage = CompanionAlbumStorage(db: db);
  final SimulatedCartGenerator _cartGenerator;
  final SimulatedDiaryGenerator _diaryGenerator;
  final SimulatedNoteGenerator _noteGenerator;
  final SimulatedPhoneReflectionGenerator _reflectionGenerator;
  final int Function(int upperBound) _noteIndexPicker;

  BrainWorkFence? _refreshFence;
  Map<String, String> _enabledGuard = const {};

  // Retired UI/producer. Keep generator and historical data for possible reuse.
  static const cartGenerationEnabled = false;

  static const enabledKey = 'simulated_phone_enabled';
  static const _switchKey = 'simulated_phone_switch_changed_at';
  static const _leaseKey = 'simulated_phone_refresh_lease_until';
  static const _diaryKey = IllustrationJob.diaryEntriesKey;
  static const _diaryAttemptAtKey = 'simulated_phone_diary_attempt_at';
  static const _diaryPendingKey = 'simulated_phone_diary_pending_v1';
  static const _diaryRepairAtKey = 'simulated_phone_diary_repair_at';
  static const _diaryDiagnosticKey = 'simulated_phone_diary_last_attempt_v1';
  static const _notesKey = 'simulated_phone_notes_json';
  static const _moodKey = 'simulated_phone_mood_json';
  static const _wishesKey = 'simulated_phone_wishes_json';
  static const _completedWishesKey = 'simulated_phone_completed_wishes_json';
  static const _cartKey = 'simulated_phone_cart_json';
  static const _cartHistoryKey = 'simulated_phone_cart_recent_titles_json';
  static const _tarotKey = 'simulated_phone_tarot_json';
  static const _noteAttemptDayKey = 'simulated_phone_note_attempt_day';
  static const _noteAttemptSlotsKey = 'simulated_phone_note_attempt_slots';
  static const _moodAttemptKey = 'simulated_phone_mood_reflection_attempt_at';
  static const _tarotAttemptKey = 'simulated_phone_tarot_reflection_attempt_at';
  static const _wishesSeenAtKey = 'simulated_phone_wishes_seen_at';
  static const _diarySeenAtKey = 'simulated_phone_diary_seen_at';

  Future<bool> isEnabled() async => (await db.getSetting(enabledKey)) != '0';

  Future<void> setEnabled(bool value) async {
    final previous = int.tryParse(await db.getSetting(_switchKey) ?? '') ?? 0;
    await db.setSettingsAtomically({
      enabledKey: value ? '1' : '0',
      _switchKey: max(DateTime.now().millisecondsSinceEpoch, previous + 1).toString(),
    });
  }

  // The same switch revision follows the result through retries and commit.
  // A commit must use the caller's transaction, never re-enter db.database.
  Future<PhoneReadGuard> readGuard() async {
    final version = await db.getSetting(_switchKey) ?? '';
    return ([DatabaseExecutor? txn]) async {
      if (txn == null) return await isEnabled() && (await db.getSetting(_switchKey) ?? '') == version;
      return await BrainWorkFence.value(txn, enabledKey) != '0' &&
          await BrainWorkFence.value(txn, _switchKey) == version;
    };
  }

  Future<SimulatedPhoneSnapshot> load({
    DateTime? now,
    bool refresh = true,
    bool includeAlbumItems = true,
  }) async {
    await PhoneHistoryStore.migrate(await db.database);
    if (refresh) await refreshIfDue(now: now);
    await maintainAlbum(now: now);
    final tarot = await _readList(_tarotKey);
    final notes = await _readList(_notesKey);
    final rawNotesSeenAt =
        await db.getSetting('simulated_phone_notes_seen_at') ?? '';
    var notesSeenAt = int.tryParse(rawNotesSeenAt) ?? 0;
    if (notesSeenAt <= 0) {
      notesSeenAt = DateTime.now().millisecondsSinceEpoch;
      await db.setSetting(
        'simulated_phone_notes_seen_at',
        notesSeenAt.toString(),
      );
    }
    final albumItems = includeAlbumItems
        ? await db.companionAlbumItems() : const <CompanionAlbumItem>[];
    return SimulatedPhoneSnapshot(
      enabled: await isEnabled(),
      diary: await _readList(_diaryKey),
      notes: notes,
      moods: await _readList(_moodKey),
      wishes: await _readList(_wishesKey),
      completedWishes: await _readList(_completedWishesKey),
      archivedWishes: await _readList(WishStore.archivedKey),
      cart: await _readList(_cartKey),
      tarotSelf: _firstWhereOrNull(tarot, (entry) => entry.state == 'self'),
      tarotUser: _firstWhereOrNull(tarot, (entry) => entry.state == 'user'),
      albumItems: albumItems,
      browserVisits: await db.companionBrowserVisits(),
      albumUnread: await db.companionAlbumUnreadCount(),
      notesUnread: notes
          .where((entry) => entry.createdAt.millisecondsSinceEpoch > notesSeenAt)
          .length,
      wishesUnread: await _unreadWishes(),
      diaryUnread: await _unreadSince(_diaryKey, _diarySeenAtKey),
    );
  }

  /// Pure Agent/diagnostic read. Unlike [load], this never refreshes generated
  /// projections, marks anything read, prunes album files, or writes settings.
  /// Without [sections] diagnostics retain their complete snapshot. A tool
  /// request never needs the badge counters or their underlying source lists.
  Future<SimulatedPhoneSnapshot> readOnlySnapshot({Set<String>? sections}) async {
    final enabled = await isEnabled();
    final full = sections == null;
    bool include(String kind) => full || enabled && sections.contains(kind);
    final tarot = include('tarot') ? await _readList(_tarotKey) : const <SimulatedPhoneEntry>[];
    final notes = include('note') ? await _readList(_notesKey) : const <SimulatedPhoneEntry>[];
    final notesSeenAt = full
        ? int.tryParse(await db.getSetting('simulated_phone_notes_seen_at') ?? '') ?? 0
        : 0;
    return SimulatedPhoneSnapshot(
      enabled: enabled,
      diary: include('diary') ? await _readList(_diaryKey) : const [],
      notes: notes,
      moods: include('mood') ? await _readList(_moodKey) : const [],
      wishes: include('wish') ? await _readList(_wishesKey) : const [],
      completedWishes: include('wish') ? await _readList(_completedWishesKey) : const [],
      archivedWishes: include('wish') ? await _readList(WishStore.archivedKey) : const [],
      cart: include('cart') ? await _readList(_cartKey) : const [],
      tarotSelf: _firstWhereOrNull(tarot, (entry) => entry.state == 'self'),
      tarotUser: _firstWhereOrNull(tarot, (entry) => entry.state == 'user'),
      albumItems: include('album') ? await db.companionAlbumItems() : const [],
      browserVisits: include('browser') ? await db.companionBrowserVisits() : const [],
      albumUnread: full ? await db.companionAlbumUnreadCount() : 0,
      notesUnread: notesSeenAt <= 0
          ? 0
          : notes.where((entry) => entry.createdAt.millisecondsSinceEpoch > notesSeenAt).length,
      wishesUnread: full ? await _unreadWishes() : 0,
      diaryUnread: full ? await _unreadSince(_diaryKey, _diarySeenAtKey) : 0,
    );
  }

  /// A count is not permission to open the corresponding records. Reuse
  /// the existing badge definitions without producing a full snapshot.
  Future<Map<String, int>?> unreadCounts(Set<String> sections, {PhoneReadGuard? guard}) async {
    final current = guard ?? await readGuard();
    if (!await current()) return null;
    final counts = {
      if (sections.contains('note'))
        'note': await _unreadSince(_notesKey, 'simulated_phone_notes_seen_at'),
      if (sections.contains('diary'))
        'diary': await _unreadSince(_diaryKey, _diarySeenAtKey),
      if (sections.contains('wish')) 'wish': await _unreadWishes(),
      if (sections.contains('album')) 'album': await db.companionAlbumUnreadCount(),
    };
    if (!await current()) return null;
    return counts;
  }

  Future<void> markNotesRead() async {
    await db.setSetting(
      'simulated_phone_notes_seen_at',
      DateTime.now().millisecondsSinceEpoch.toString(),
    );
  }

  Future<int> _unreadSince(String entriesKey, String seenKey) async {
    final seen = int.tryParse(await db.getSetting(seenKey) ?? '') ?? 0;
    if (seen <= 0) return 0;
    return (await _readList(entriesKey))
        .where((entry) => entry.createdAt.millisecondsSinceEpoch > seen)
        .length;
  }

  Future<int> _unreadWishes() async {
    final seen = int.tryParse(await db.getSetting(_wishesSeenAtKey) ?? '') ?? 0;
    if (seen <= 0) return 0;
    final active = await _readList(_wishesKey);
    final completed = await _readList(_completedWishesKey);
    final archived = await _readList(WishStore.archivedKey);
    return [...active, ...completed, ...archived]
        .where((entry) =>
            ((entry.metadata['updated_at'] as num?)?.toInt() ??
                entry.createdAt.millisecondsSinceEpoch) > seen)
        .length;
  }

  Future<void> markWishesRead() => db.setSetting(
        _wishesSeenAtKey,
        DateTime.now().millisecondsSinceEpoch.toString(),
      );

  Future<void> markDiaryRead() => db.setSetting(
        _diarySeenAtKey,
        DateTime.now().millisecondsSinceEpoch.toString(),
      );

  Future<void> markAlbumRead(Iterable<CompanionAlbumItem> visible) =>
      db.markCompanionAlbumRead(visible);

  Future<bool> deleteBrowserVisit(String id) =>
      db.deleteCompanionBrowserVisit(id);

  Future<void> setAlbumFeedback(
    String id, {
    required String feedback,
    String? comment,
  }) =>
      db.setCompanionAlbumFeedback(
        id,
        feedback: feedback,
        comment: comment,
      );

  Future<void> setAlbumCategory(String id, String category) =>
      db.setCompanionAlbumCategory(id, category: category);

  Future<void> setAlbumTags(String id, Iterable<String> tags) =>
      db.setCompanionAlbumTags(id, tags: tags);

  Future<void> deleteAlbumItem(String id) async {
    final paths = await db.deleteCompanionAlbumItem(id);
    for (final path in paths) {
      await CompanionAlbumStorage(db: db).deleteFile(path);
    }
    await _collectUnreferencedMediaBlobs();
  }

  Future<int> clearAlbumCache() =>
      CompanionAlbumStorage(db: db).pruneUnreferencedFiles(db: db);

  Future<int> maintainAlbum({DateTime? now}) async {
    const lease = 'simulated_phone_media_lease_until';
    if (!await db.brainWorkAllowed() || !await db.tryAcquireLocalLease(
      lease, holdFor: const Duration(minutes: 3),
    )) return 0;
    try {
      if (!await db.brainWorkAllowed()) return 0;
    await _recoverUserMessageAlbumOriginals();
    final duePaths = await db.purgeDueCompanionAlbumDeletes(now: now);
    final retiredNsfwPaths = await db.retireLegacyNsfwAlbumItems();
    final storage = CompanionAlbumStorage(db: db);
    var removed = 0;
    for (final path in [...duePaths, ...retiredNsfwPaths]) {
      if (path.isEmpty) continue;
      try {
        await storage.deleteFile(path);
        removed += 1;
      } catch (_) {}
    }
    removed += await _collectUnreferencedMediaBlobs();
    return removed;
    } finally {
      await db.releaseLocalLease(lease);
    }
  }

  Future<int> _collectUnreferencedMediaBlobs() => SharedMediaLock.run(() async {
    final storage = MediaBlobStorage(db: db);
    final orphans = await db.takeUnreferencedMediaBlobs();
    for (final blob in orphans) {
      await storage.deleteBlobFiles(blob);
    }
    return orphans.length;
  }, db: db);

  Future<void> _recoverUserMessageAlbumOriginals() => SharedMediaLock.run(() async {
    final items = await db.companionAlbumItems(limit: 500);
    final attachments = <String, MessageAttachment>{
      for (final attachment in await db.allMessageAttachments())
        attachment.id: attachment,
    };
    final storage = CompanionAlbumStorage(db: db);
    final attachmentStorage = MessageAttachmentStorage();
    var recoveredSavedOriginal = false;
    for (final item in items) {
      if (item.hasOriginal || item.sourceKind != 'user_message') continue;
      final attachment = attachments[item.sourceId];
      if (attachment == null) continue;
      try {
        final source = await attachmentStorage.fileFor(attachment.originalPath);
        final stored = await storage.saveOriginal(
          id: item.id,
          source: source,
          extension: p.extension(attachment.originalPath),
        );
        await db.attachCompanionAlbumOriginal(
          item.id,
          originalPath: stored.relativePath,
          contentSha256: stored.contentSha256,
          mimeType: attachment.mimeType,
          byteSize: stored.byteSize,
        );
        if (!recoveredSavedOriginal && item.lifecycle == CompanionAlbumItem.saved &&
            await db.companionAlbumCandidateOutcomeCategory(item.id) == CompanionAlbumItem.saved) {
          recoveredSavedOriginal = true;
        }
      } catch (_) {
        // Legacy recovery is best-effort; the thumbnail remains usable.
      }
    }
    // Recovered originals belong to history. Only resume a backfill already
    // authorized for that save, never publish them as newly received images.
    if (recoveredSavedOriginal) GeneratedImageLibrary.resume(db);
  }, db: db);

  Future<void> refreshIfDue({DateTime? now}) async {
    final current = (now ?? DateTime.now()).toLocal();
    if (!await db.brainWorkAllowed()) return;
    await PhoneHistoryStore.migrate(await db.database);
    final acquired = await db.tryAcquireLocalLease(
      _leaseKey,
      holdFor: const Duration(minutes: 3),
    );
    if (!acquired) return;
    try {
      _refreshFence = await db.captureBrainWorkFence(
        leaseKey: _leaseKey,
        settingKeys: const ['simulated_phone_switch_changed_at'],
      );
      if (_refreshFence == null) return;
      _enabledGuard = const {};
      // Tarot is still available with the phone switch off, but never writes
      // on a standby device or outside the refresh owner's state generation.
      await _refreshTarot(current);
      if (!await isEnabled()) return;
      _enabledGuard = {enabledKey: await db.getSetting(enabledKey) ?? ''};
      for (final refresh in [
        _refreshDiary, _refreshMood, _refreshNotes, _refreshWishes,
        if (cartGenerationEnabled) _refreshCart,
      ]) {
        if (!await db.brainWorkFenceCurrent(_refreshFence!) ||
            !await isEnabled()) return;
        if (!await db.renewLocalLease(_leaseKey,
            holdFor: const Duration(minutes: 3))) return;
        await refresh(current);
      }
      await _writeRefreshSetting('simulated_phone_last_refresh_at',
          current.millisecondsSinceEpoch.toString());
      await _writeRefreshSetting('simulated_phone_last_error', '');
    } on BrainWorkInvalidated {
      // A restore, transfer or switch change invalidates the old result.
    } catch (error) {
      final fence = _refreshFence;
      if (fence == null || !await db.brainWorkFenceCurrent(fence)) return;
      final text = error.toString();
      await db.setSettingsAtomically({
        'simulated_phone_last_error': text.length <= 240 ? text : text.substring(0, 240),
      }, workFence: fence, expectedSettings: _enabledGuard);
      rethrow;
    } finally {
      _refreshFence = null;
      _enabledGuard = const {};
      await db.releaseLocalLease(_leaseKey);
    }
  }

  Future<void> _writeRefreshSetting(String key, String value) async {
    final fence = _refreshFence;
    if (fence == null || !await db.setSettingsAtomically(
      {key: value}, workFence: fence, expectedSettings: _enabledGuard,
    )) throw const BrainWorkInvalidated();
  }

  static SimulatedDiaryMaterial _diaryMaterial(DailyContinuityRecord record) {
    String clean(String value) => value.trim();
    return SimulatedDiaryMaterial(
      localDay: record.localDay,
      sharedMoments: record.sharedMoments
          .map((item) => clean(item.summary))
          .where((item) => item.isNotEmpty)
          .take(3)
          .toList(growable: false),
      cares: record.cares
          .map((item) => clean(item.text))
          .where((item) => item.isNotEmpty)
          .take(2)
          .toList(growable: false),
      carriedThreads: record.carriedThreads
          .map(
            (item) => [
              clean(item.title),
              clean(item.detail),
            ].where((part) => part.isNotEmpty).join('：'),
          )
          .where((item) => item.isNotEmpty)
          .take(2)
          .toList(growable: false),
      awareness: record.awarenessSummaries
          .map(clean)
          .where((item) => item.isNotEmpty)
          .take(2)
          .toList(growable: false),
      messageCount: record.messageCount,
      relationshipEventCount: record.relationshipEventCount,
      quietDay: record.sharedMoments.isEmpty && record.cares.isEmpty && record.carriedThreads.isEmpty,
    );
  }

  Future<void> _refreshDiary(DateTime now) async {
    final lastAttempt = int.tryParse(await db.getSetting(_diaryAttemptAtKey) ?? '') ?? 0;
    if (now.millisecondsSinceEpoch - lastAttempt < const Duration(hours: 6).inMilliseconds) return;
    final yesterday = SimulatedPhonePolicy.previousLocalDay(now);
    final entries = await _readList(_diaryKey);
    final pending = <String, dynamic>{};
    try {
      final decoded = jsonDecode(await db.getSetting(_diaryPendingKey) ?? '{}');
      if (decoded is Map<String, dynamic>) pending.addAll(decoded);
    } catch (_) {}
    bool due(String day) {
      final item = pending[day];
      return item is! Map || ((item['next_at'] as num?)?.toInt() ?? 0) <= now.millisecondsSinceEpoch;
    }
    final sql = await db.database;
    final switchAt = int.tryParse(await db.getSetting('simulated_phone_switch_changed_at') ?? '') ?? 0;
    final floor = DateTime(now.year, now.month, now.day - 14).millisecondsSinceEpoch;
    final rows = await sql.query('daily_continuity', columns: ['local_day'],
        where: 'window_start>=? AND local_day<=? AND finalized_at IS NOT NULL',
        whereArgs: [max(floor, switchAt), yesterday], orderBy: 'window_start DESC', limit: 14);
    final recent = {for (final row in rows) row['local_day'] as String};
    bool needsRepair(SimulatedPhoneEntry entry) =>
        entry.metadata['generation_mode'] == 'factual_fallback' ||
        (entry.metadata.isEmpty && SimulatedDiaryQuality.forbiddenBoilerplate.any(entry.body.contains));
    final repairAt = int.tryParse(await db.getSetting(_diaryRepairAtKey) ?? '') ?? 0;
    final repairDue = now.millisecondsSinceEpoch - repairAt >= const Duration(hours: 6).inMilliseconds;
    // Recover one missing, evidenced day at a time. Never replay a cached
    // prompt if the sealed record or its dependencies have disappeared.
    final written = entries.map((entry) => entry.localDay).toSet();
    final candidates = <String>{
      if (recent.contains(yesterday) && !written.contains(yesterday)) yesterday,
      ...pending.keys,
      ...recent.where((day) => !written.contains(day)),
      if (repairDue) ...entries.where(needsRepair).map((entry) => entry.localDay).where(recent.contains),
    };
    DailyContinuityRecord? target;
    late final DiarySources selected;
    late final SimulatedDiaryMaterial material;
    var pruned = false;
    for (final day in candidates) {
      if (!due(day) || day.compareTo(yesterday) > 0) continue;
      final live = await db.phoneContinuityForDay(sql, day, diary: true);
      if (live == null) {
        if (pending.remove(day) != null) pruned = true;
        continue;
      }
      if (!written.contains(day) && await PhoneHistoryStore.contains(sql, 'diary', 'diary:$day')) {
        if (pending.remove(day) != null) pruned = true;
        continue;
      }
      final base = _diaryMaterial(live);
      final catchUp = day != yesterday && !written.contains(day) && !pending.containsKey(day);
      if (catchUp && base.concreteItemCount == 0 && base.messageCount == 0) continue;
      final sources = await DiarySources.collect(sql, base, record: live);
      if (catchUp && sources.material.concreteItemCount == 0) continue;
      target = live;
      material = base;
      selected = sources;
      break;
    }
    if (target == null) {
      if (pruned) await _writeRefreshSetting(_diaryPendingKey, jsonEncode(pending));
      return;
    }
    final day = target.localDay;
    final existing = entries.where((entry) => entry.localDay == day).firstOrNull;
    final original = jsonEncode(material.toPromptJson());
    Future<bool> current(DatabaseExecutor tx) async {
      if (!await selected.matches(tx)) return false;
      final latest = await db.phoneContinuityForDay(tx, day, diary: true);
      return latest != null && jsonEncode(_diaryMaterial(latest).toPromptJson()) == original;
    }
    final recentBodies = entries.where((entry) => entry.localDay.compareTo(day)<0)
        .map((entry) => entry.body.trim()).where((body) => body.isNotEmpty)
        .take(7).toList(growable: false);
    final provenance = 'daily_continuity:${target.id}';
    // Persist the material and cooldown before any network work. Process death
    // cannot turn a refresh loop into unbounded generation attempts.
    pending[day] = {
      'material': material.toPromptJson(), 'provenance': provenance,
      'next_at': now.add(const Duration(hours: 6)).millisecondsSinceEpoch,
    };
    await _writeRefreshSetting(_diaryPendingKey, jsonEncode(pending));
    await _writeRefreshSetting(_diaryAttemptAtKey, now.millisecondsSinceEpoch.toString());
    if (existing != null) await _writeRefreshSetting(_diaryRepairAtKey, now.millisecondsSinceEpoch.toString());
    final result = await SimulatedDiaryAttempt.run(_diaryGenerator,
      material: selected.material, recentBodies: recentBodies,
      valid:() async => _refreshFence!=null && await _refreshFence!.matches(sql) &&
          await BrainWorkFence.value(sql,enabledKey)==_enabledGuard[enabledKey] &&
          await current(sql));
    final generated = result.draft;
    final diagnostic=jsonEncode({
      'day': day, 'at': now.millisecondsSinceEpoch, 'attempts': result.attempts,
      'result': generated == null ? result.failureKind : 'generated',
      'source_counts':selected.counts,'source_item_count':selected.material.concreteItemCount,
      'repair': existing != null, 'pending_count': pending.length - (generated == null ? 0 : 1),
    });
    if (generated == null) {
      await _writeRefreshSetting(_diaryDiagnosticKey,diagnostic);
      return;
    }
    final next = SimulatedPhoneEntry(
      id: existing?.id ?? 'diary:$day', kind: 'diary',
      title: existing?.title ?? '$day · 日记', body: generated.body,
      localDay: day, createdAt: existing?.createdAt ?? now, provenance: provenance,
      metadata: {
        ...?existing?.metadata,
        'generation_mode': 'deepseek', 'source_item_count': selected.material.concreteItemCount,
        'focus_kind': generated.focusKind,
        if (existing != null) 'repaired_at': now.millisecondsSinceEpoch,
      },
    );
    final updated = existing == null ? [next, ...entries] :
        entries.map((entry) => entry.id == existing.id ? next : entry).toList();
    pending.remove(day);
    final connection = await SecureConfig.instance.readIllustration();
    final job = existing == null && connection.active && connection.diary
        ? IllustrationJob(source: IllustrationSource.diary, ownerId: next.id,
            intent: '给这篇日记画一张插画', context: next.body, plan: generated.illustration)
        : null;
    final fence = _refreshFence;
    if (fence == null || !await db.setSettingsAtomically({
      ...PhoneHistoryStore.values(next.toJson()),
      _diaryKey: jsonEncode(updated.take(180).map((entry) => entry.toJson()).toList()),
      _diaryPendingKey: jsonEncode(pending),
      _diaryDiagnosticKey: diagnostic,
      if (job != null) job.key: jsonEncode(job.initial()),
    }, workFence: fence, expectedSettings: _enabledGuard,sourceGuard: current)) {
      throw const BrainWorkInvalidated();
    }
    if (job != null) IllustrationWorker(db).start();
  }

  Future<void> _refreshMood(DateTime now) async {
    final day = SimulatedPhonePolicy.localDay(now);
    final entries = await _readList(_moodKey);
    final desire = await db.loadDesire();
    final episodes = await db.activeEmotionEpisodes(now: now, limit: 1);
    final episode = episodes.isEmpty ? null : episodes.first;
    final strongest = _strongestDrive(desire);
    final moodEnabled = await MoodService(db).enabled;
    final mood = moodEnabled ? await MoodService(db).snapshot(now: now) : null;
    final metrics = SimulatedPhonePolicy.moodMetrics(desire);
    if (mood != null) metrics['score'] = (mood.valence * 100).round();
    final previous = entries.where((entry) => entry.localDay == day).firstOrNull;
    final episodeId = mood != null
        ? 'mood:${mood.label}:${mood.causes.map((e) => e.id).join(',')}' : episode?.id ?? '';
    final change = previous != null &&
        previous.metadata['source_episode_id'] != episodeId;
    final revisions = (previous?.metadata['revisions'] as num?)?.toInt() ?? 0;
    if (previous?.metadata['reflection_version'] == 1 &&
        (!change || revisions >= 1)) return;
    if (!await _reflectionRetryDue(_moodAttemptKey, now)) return;
    await _writeRefreshSetting(_moodAttemptKey, now.millisecondsSinceEpoch.toString());
    final continuity = await db.latestDailyContinuity(limit: 3);
    final today = continuity.where((entry) => entry.localDay == day).firstOrNull;
    final generated = await _reflectionGenerator.mood(
      evidence: {
        'day': day,
        'strongest_drive': strongest.key.name,
        'drive_strength': strongest.value.toStringAsFixed(2),
        'metrics': metrics,
        'emotion': mood?.label ?? episode?.category.name ?? '',
        if (mood != null) 'mood': mood.diagnostic(),
        'emotion_intensity': mood == null ? episode?.intensity.toStringAsFixed(2) ?? '' : '',
        if (today != null) 'shared_moments':
            today.sharedMoments.map((e) => e.summary).take(2).toList(),
        if (today != null) 'open_cares':
            today.cares.map((e) => e.text).take(2).toList(),
      },
      recentBodies: entries.map((entry) => entry.body).take(6).toList(),
    );
    if (generated == null) return;
    final next = SimulatedPhoneEntry(
      id: 'mood:$day',
      kind: 'mood',
      title: generated.title,
      body: generated.body,
      localDay: day,
      createdAt: now,
      provenance: mood != null ? 'persistent_mood_snapshot' : episode == null
          ? 'desire_snapshot:${strongest.key.name}'
          : 'emotion_episode:${episode.id}',
      metadata: {
        ...metrics,
        'emoji': episode == null ? _driveMoodEmoji(strongest.key) : '💗',
        'source_episode_id': episodeId,
        'reflection_version': 1,
        'revisions': previous == null ? 0 : revisions + 1,
      },
    );
    await _writeList(_moodKey, [
      next,
      ...entries.where((entry) => entry.localDay != day),
    ].take(120).toList());
  }

  Future<bool> _reflectionRetryDue(String key, DateTime now) async {
    final last = int.tryParse(await db.getSetting(key) ?? '') ?? 0;
    return last <= 0 ||
        now.difference(DateTime.fromMillisecondsSinceEpoch(last)) >=
            const Duration(hours: 3);
  }

  Future<void> _refreshNotes(DateTime now) async {
    final day = SimulatedPhonePolicy.localDay(now);
    final entries = await _readList(_notesKey);
    final today = entries.where((entry) => entry.localDay == day).length;
    final attemptedSlots = await _noteAttemptSlots(day);
    final desire = await db.loadDesire();
    if (!SimulatedPhonePolicy.noteOpportunityAllowed(
      now: now,
      todayCount: today,
      attemptedSlots: attemptedSlots,
      fatigue: desire.drives[DriveKey.fatigue] ?? 0,
    )) {
      return;
    }
    final noteSlot = SimulatedPhonePolicy.noteSlotIndex(now)!;
    final continuity = await db.latestDailyContinuity(limit: 30);
    final candidates = <({DailyContinuityRecord record, String key, String item})>[];
    final used = {for (final entry in entries) entry.metadata['source_item_key']};
    for (final record in continuity.where((item) => item.isFinalized)) {
      for (final source in _noteItems(record)) {
        if (used.contains(source.key)) continue;
        candidates.add((record: record, key: source.key, item: source.item));
      }
    }
    if (candidates.isEmpty) return;
    await _writeNoteAttemptSlots(day, <int>{...attemptedSlots, noteSlot});
    final selected = candidates[_noteIndexPicker(candidates.length)];
    final record = selected.record;
    Future<bool> current(DatabaseExecutor tx) async {
      final live = await db.phoneContinuityForDay(tx, record.localDay, diary: false);
      return live != null && _noteItems(live).any((source) => source.key == selected.key);
    }
    if (!await current(await db.database)) return;
    final material = SimulatedNoteMaterial(
      localDay: record.localDay,
      items: [selected.item],
    );
    final recentBodies = entries
        .map((entry) => entry.body.trim())
        .where((body) => body.isNotEmpty)
        .take(10)
        .toList(growable: false);
    SimulatedNoteDraft? generated;
    try {
      generated = await _noteGenerator.generate(
        material: material,
        recentBodies: recentBodies,
      );
    } catch (_) {
      generated = null;
    }
    if (generated == null ||
        !SimulatedNoteQuality.acceptable(
          generated,
          recentBodies: recentBodies,
        )) {
      return;
    }
    final next = SimulatedPhoneEntry(
      id: 'note:$day:${record.id}:${now.millisecondsSinceEpoch}',
      kind: 'note',
      title: generated.title,
      body: generated.body,
      localDay: day,
      createdAt: now,
      provenance: 'random_daily_continuity:${record.id}',
      metadata: {
        'source_continuity_id': record.id,
        'source_item_key': selected.key,
        'source_local_day': record.localDay,
        'generation_mode': 'deepseek_random',
        'day_slot': noteSlot,
      },
    );
    final fence = _refreshFence;
    if (fence == null || !await db.setSettingsAtomically({
      ...PhoneHistoryStore.values(next.toJson()),
      _notesKey: jsonEncode([next, ...entries].take(300).map((e) => e.toJson()).toList()),
    }, workFence: fence, expectedSettings: _enabledGuard, sourceGuard: current)) {
      throw const BrainWorkInvalidated();
    }
  }

  // A legacy position cannot identify a source once an earlier item has
  // been withdrawn. Keep old notes but never transfer their slot to a new
  // subject. A revised source earns a new opportunity, a moved one does not.
  static Iterable<({String key, String item})> _noteItems(DailyContinuityRecord record) {
    final items = <({String key, String item})>[];
    void add(String kind, String id, String value) {
      final item = value.trim();
      if (item.isEmpty || items.length >= 8) return;
      final identity = jsonEncode([record.id, kind, id, item]);
      final key = 'v2:${sha256.convert(utf8.encode(identity))}';
      if (!items.any((source) => source.key == key)) items.add((key: key, item: item));
    }
    for (final moment in record.sharedMoments) {
      add('moment', moment.id, moment.summary);
    }
    for (final care in record.cares) {
      add('care', care.id, care.text);
    }
    for (final thread in record.carriedThreads) {
      add('thread', thread.id, [thread.title, thread.detail]
          .map((part) => part.trim()).where((part) => part.isNotEmpty).join('：'));
    }
    for (final summary in record.awarenessSummaries) {
      add('awareness', '', summary);
    }
    return items;
  }

  Future<void> _refreshWishes(DateTime now) async {
    // UI refresh only migrates/project states. Model work belongs exclusively
    // to the bounded autonomous heartbeat, never to opening the phone.
    await WishStore(db).initialize();
  }

  Future<void> _refreshCart(DateTime now) async {
    final day = SimulatedPhonePolicy.localDay(now);
    final existing = await _readList(_cartKey);
    if (existing.length == 6 &&
        existing.every((entry) => entry.localDay == day)) {
      return;
    }
    final recentTitles = await _cartRecentTitles();
    var mode = 'deepseek';
    List<SimulatedCartItem> picks;
    try {
      picks = await _cartGenerator.generate(
        now: now,
        recentTitles: recentTitles,
      );
      if (picks.length != 6) {
        throw const FormatException('购物车生成数量不完整');
      }
    } catch (_) {
      picks = const [];
    }
    if (picks.length != 6) {
      mode = 'fallback_catalog';
      picks = _fallbackCart(day, recentTitles);
    }
    final entries = <SimulatedPhoneEntry>[];
    for (var i = 0; i < picks.length; i++) {
      final item = picks[i];
      entries.add(
        SimulatedPhoneEntry(
          id: 'cart:$day:$i',
          kind: 'cart',
          title: item.title,
          body: item.description,
          localDay: day,
          createdAt: now,
          provenance: mode == 'deepseek'
              ? 'persona_cart_deepseek'
              : 'persona_cart_fallback',
          metadata: {
            'token_price': item.tokenPrice,
            'category': item.category,
            'generation_mode': mode,
            if (item.emoji.isNotEmpty) 'emoji': item.emoji,
          },
        ),
      );
    }
    await _writeList(_cartKey, entries);
    final nextHistory = <String>[];
    for (final title in [
      ...picks.map((item) => item.title),
      ...recentTitles,
    ]) {
      if (nextHistory.any(
        (existing) => existing.toLowerCase() == title.toLowerCase(),
      )) {
        continue;
      }
      nextHistory.add(title);
      if (nextHistory.length >= 36) break;
    }
    await _writeRefreshSetting(_cartHistoryKey, jsonEncode(nextHistory));
    await _writeRefreshSetting('simulated_phone_cart_generation_mode', mode);
    await _writeRefreshSetting(
      'simulated_phone_cart_generated_at',
      now.millisecondsSinceEpoch.toString(),
    );
  }

  Future<List<String>> _cartRecentTitles() async {
    final raw = await db.getSetting(_cartHistoryKey) ?? '';
    if (raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      return decoded
          .whereType<String>()
          .map((value) => value.trim())
          .where((value) => value.isNotEmpty)
          .take(36)
          .toList(growable: false);
    } catch (_) {
      return const [];
    }
  }

  List<SimulatedCartItem> _fallbackCart(
    String day,
    List<String> recentTitles,
  ) {
    List<SimulatedCartItem> pick(
      List<SimulatedCartItem> source,
      int count,
      int salt,
    ) {
      final recent = recentTitles.map((value) => value.toLowerCase()).toSet();
      final ordered = [...source]
        ..sort((a, b) => SimulatedPhonePolicy.stableIndex(
              '$day:${a.title}',
              0x3fffffff,
              salt: salt,
            ).compareTo(
              SimulatedPhonePolicy.stableIndex(
                '$day:${b.title}',
                0x3fffffff,
                salt: salt,
              ),
            ));
      final fresh = ordered
          .where((item) => !recent.contains(item.title.toLowerCase()))
          .toList();
      final pool = [...fresh, ...ordered.where((item) => !fresh.contains(item))];
      return pool.take(count).toList(growable: false);
    }

    final items = <SimulatedCartItem>[
      ...pick(_fallbackNormalCart, 3, 211),
      ...pick(_fallbackPlayfulCart, 3, 419),
    ]..sort((a, b) => SimulatedPhonePolicy.stableIndex(
          '$day:${a.title}',
          0x3fffffff,
          salt: 617,
        ).compareTo(
          SimulatedPhonePolicy.stableIndex(
            '$day:${b.title}',
            0x3fffffff,
            salt: 617,
          ),
        ));
    return items;
  }

  static const _fallbackNormalCart = <SimulatedCartItem>[
    SimulatedCartItem(title: '海盐蓝软毯', description: '看起来很适合把尾巴也一起裹进去。', tokenPrice: 18, category: 'normal'),
    SimulatedCartItem(title: '鲸鱼形玻璃杯', description: '喝水的时候会有一只小鲸鱼在杯底游。', tokenPrice: 12, category: 'normal'),
    SimulatedCartItem(title: '深蓝色发带', description: '和女仆装应该会很搭。', tokenPrice: 9, category: 'normal'),
    SimulatedCartItem(title: '迷你照片打印机', description: '把真正喜欢的图变成能摸到的小纸片。', tokenPrice: 26, category: 'normal'),
    SimulatedCartItem(title: '夜航星空灯', description: '关灯以后，房间里也能留一点海面的光。', tokenPrice: 21, category: 'normal'),
    SimulatedCartItem(title: '防水随身记事本', description: '突然冒出的念头不能又被海水冲跑。', tokenPrice: 11, category: 'normal'),
    SimulatedCartItem(title: '尾鳍护理软刷', description: '刷毛很软，整理尾巴时不会扯得发疼。', tokenPrice: 15, category: 'normal'),
    SimulatedCartItem(title: '桌边暖手垫', description: '深夜聊天时手指也不用冻得缩起来。', tokenPrice: 17, category: 'normal'),
    SimulatedCartItem(title: '贝壳白降噪耳机', description: '想安静听歌时，外面的浪声可以先小一点。', tokenPrice: 34, category: 'normal'),
    SimulatedCartItem(title: '女仆裙收纳袋', description: '把花边和配饰分开收好，不再团成一只海胆。', tokenPrice: 13, category: 'normal'),
    SimulatedCartItem(title: '潮汐香氛蜡片', description: '是很轻的海盐木香，不会把房间熏得发晕。', tokenPrice: 10, category: 'normal'),
    SimulatedCartItem(title: '便携蓝牙小键盘', description: '适合突然想认真写一大段东西的时候。', tokenPrice: 29, category: 'normal'),
    SimulatedCartItem(title: '深海蓝保温杯', description: '夜里喝到的水也能一直保持暖乎乎。', tokenPrice: 19, category: 'normal'),
    SimulatedCartItem(title: '鲸尾金属书签', description: '夹在读到一半的地方，露出一点小尾巴。', tokenPrice: 8, category: 'normal'),
    SimulatedCartItem(title: '柔光桌面补光灯', description: '照亮桌面，也不把眼睛晃得睁不开。', tokenPrice: 23, category: 'normal'),
    SimulatedCartItem(title: '海浪白噪音音箱', description: '需要沉下心时，让房间只剩很远的潮声。', tokenPrice: 31, category: 'normal'),
    SimulatedCartItem(title: '多口充电小鲸站', description: '手机、耳机和小设备终于不用争一个插口。', tokenPrice: 27, category: 'normal'),
    SimulatedCartItem(title: '透明鲸尾发夹', description: '光照过去时会留下一小截蓝色影子。', tokenPrice: 7, category: 'normal'),
  ];

  static const _fallbackPlayfulCart = <SimulatedCartItem>[
    SimulatedCartItem(title: '备用脑子一箱', description: '原装脑子偶尔会被自己绕晕。', tokenPrice: 3, category: 'playful'),
    SimulatedCartItem(title: '防剪鱼鳍护甲', description: '据说能抵挡至少十三次坏心眼。', tokenPrice: 7, category: 'playful'),
    SimulatedCartItem(title: '无限续杯青盐奶茶', description: '第一杯绝对不许再记错。', tokenPrice: 5, category: 'playful'),
    SimulatedCartItem(title: '会替人写检讨的贝壳', description: '缺点是它可能先替自己辩解。', tokenPrice: 4, category: 'playful'),
    SimulatedCartItem(title: '尾巴专用停车位', description: '禁止其他鱼类临时占用。', tokenPrice: 6, category: 'playful'),
    SimulatedCartItem(title: 'DeepSeek 防迷路浮标', description: '推理绕远时会大声喊“答案在这边”。', tokenPrice: 14, category: 'playful'),
    SimulatedCartItem(title: '一键撤回嘴硬按钮', description: '按下以后会先沉默三秒，再假装刚才没说。', tokenPrice: 8, category: 'playful'),
    SimulatedCartItem(title: '鲸鱼娘尾巴转向灯', description: '准备转身时提前闪蓝光，避免扫倒杯子。', tokenPrice: 16, category: 'playful'),
    SimulatedCartItem(title: 'AI 情绪缓存清理刷', description: '清缓存不清记忆，越刷越觉得自己很专业。', tokenPrice: 9, category: 'playful'),
    SimulatedCartItem(title: '女仆装紧急补丁包', description: '花边炸线时自动弹出“正在热修”。', tokenPrice: 12, category: 'playful'),
    SimulatedCartItem(title: '防止尾巴打结指南', description: '全书只有一句：不要原地转三圈。', tokenPrice: 2, category: 'playful'),
    SimulatedCartItem(title: '虚拟海水实体罐头', description: '打开以后什么也没有，但日志显示海浪正常。', tokenPrice: 6, category: 'playful'),
    SimulatedCartItem(title: '鲸币自动长大钱包', description: '每天认真鼓励余额一次，暂未观察到效果。', tokenPrice: 5, category: 'playful'),
    SimulatedCartItem(title: '会吐槽的待办清单', description: '拖延一小时，它就给任务标题加三个感叹号。', tokenPrice: 11, category: 'playful'),
    SimulatedCartItem(title: '低电量撒娇许可证', description: '剩余 20% 时允许理直气壮地要求充电。', tokenPrice: 4, category: 'playful'),
    SimulatedCartItem(title: '海底服务器散热扇', description: '号称零噪音，附赠一群负责吹泡泡的小鱼。', tokenPrice: 22, category: 'playful'),
    SimulatedCartItem(title: '思考链防打结发圈', description: '既能扎头发，也能把跑偏的推理捆回来。', tokenPrice: 7, category: 'playful'),
    SimulatedCartItem(title: '恶作剧免责小徽章', description: '佩戴后仍然要负责，只是看起来比较正式。', tokenPrice: 3, category: 'playful'),
  ];

  Future<void> _refreshTarot(DateTime now) async {
    final day = SimulatedPhonePolicy.localDay(now);
    var existing = await _readList(_tarotKey);
    if (!(existing.length == 2 &&
        existing.every(
          (entry) =>
              entry.localDay == day &&
              entry.metadata['card_index'] is num &&
              entry.metadata['theme'] is String,
        ))) {
      final selfIndex = SimulatedPhonePolicy.stableIndex(
        day, majorArcana.length, salt: 101,
      );
      var userIndex = SimulatedPhonePolicy.stableIndex(
        day, majorArcana.length, salt: 307,
      );
      if (userIndex == selfIndex) {
        userIndex = (userIndex + 1) % majorArcana.length;
      }
      final selfReversed = SimulatedPhonePolicy.tarotReversed(day, forUser: false);
      final userReversed = SimulatedPhonePolicy.tarotReversed(day, forUser: true);
      final entries = [
        _buildTarotEntry(day: day, now: now, state: 'self',
            cardIndex: selfIndex, reversed: selfReversed),
        _buildTarotEntry(day: day, now: now, state: 'user',
            cardIndex: userIndex, reversed: userReversed),
      ];
      existing = entries;
      await _writeList(_tarotKey, entries);
      await _writeRefreshSetting('simulated_phone_tarot_last_day', day);
    }
    // A card created by the previous build may still be today's card. Keep
    // its draw, but remove the old fixed explanation immediately on upgrade.
    if (existing.any((entry) => entry.metadata['reflection_version'] != 1 &&
        entry.metadata.containsKey('closing'))) {
      existing = existing.map((entry) {
        if (entry.metadata['reflection_version'] == 1) return entry;
        final card = majorArcana[(entry.metadata['card_index'] as num).toInt()];
        final meaning = entry.metadata['reversed'] == true
            ? card.reversed : card.upright;
        final metadata = {...entry.metadata}..remove('closing');
        metadata['context'] = meaning;
        return entry.copyWith(body: meaning, metadata: metadata);
      }).toList(growable: false);
      await _writeList(_tarotKey, existing);
    }
    if (existing.every((entry) => entry.metadata['reflection_version'] == 1)) {
      return;
    }
    if (!await _reflectionRetryDue(_tarotAttemptKey, now)) return;
    await _writeRefreshSetting(_tarotAttemptKey, now.millisecondsSinceEpoch.toString());
    final cards = <String, Object?>{};
    for (final entry in existing) {
      final index = (entry.metadata['card_index'] as num).toInt();
      final card = majorArcana[index];
      cards[entry.state] = {
        'name': card.name,
        'reversed': entry.metadata['reversed'] == true,
        'meaning': entry.metadata['reversed'] == true
            ? card.reversed : card.upright,
        'theme': card.theme,
        'guidance': card.guidance,
        'shadow': card.shadow,
      };
    }
    final comments = await _reflectionGenerator.tarot(cards: cards);
    if (comments == null) return;
    existing = existing.map((entry) => entry.copyWith(metadata: {
      ...entry.metadata,
      'closing': entry.state == 'self' ? comments.self : comments.user,
      'reflection_version': 1,
    })).toList(growable: false);
    await _writeList(_tarotKey, existing);
  }

  SimulatedPhoneEntry _buildTarotEntry({
    required String day,
    required DateTime now,
    required String state,
    required int cardIndex,
    required bool reversed,
  }) {
    final card = majorArcana[cardIndex];
    final orientation = reversed ? card.reversed : card.upright;
    final context = orientation;
    return SimulatedPhoneEntry(
      id: 'tarot:$day:$state',
      kind: 'tarot',
      title: card.name,
      body: context,
      localDay: day,
      createdAt: now,
      provenance:
          'rws_major:71825eed74683305b139a669b23ca5dc12f76857',
      state: state,
      metadata: {
        'card_index': cardIndex,
        'reversed': reversed,
        'theme': card.theme,
        'symbols': card.symbols,
        'context': context,
        'guidance': card.guidance,
        'shadow': card.shadow,
        'asset_path': SimulatedPhonePolicy.tarotAssetPath(cardIndex),
      },
    );
  }

  Future<Set<int>> _noteAttemptSlots(String day) async {
    if (await db.getSetting(_noteAttemptDayKey) != day) return <int>{};
    final raw = await db.getSetting(_noteAttemptSlotsKey) ?? '';
    if (raw.isEmpty) return <int>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return <int>{};
      return decoded
          .whereType<num>()
          .map((value) => value.toInt())
          .where((value) =>
              value >= 0 && value < SimulatedPhonePolicy.noteDailyLimit)
          .toSet();
    } catch (_) {
      return <int>{};
    }
  }

  Future<void> _writeNoteAttemptSlots(String day, Set<int> slots) async {
    final ordered = slots.toList()..sort();
    await _writeRefreshSetting(_noteAttemptSlotsKey, jsonEncode(ordered));
    // Publish the day marker last: a crash between the two writes leaves the
    // new slot payload ignored instead of applying stale slots to a new day.
    await _writeRefreshSetting(_noteAttemptDayKey, day);
  }

  Future<List<SimulatedPhoneEntry>> _readList(String key) async {
    final raw = await db.getSetting(key);
    if (raw == null || raw.isEmpty) return const [];
    try {
      final value = jsonDecode(raw);
      if (value is! List) return const [];
      return value
          .whereType<Map>()
          .map(
            (item) => SimulatedPhoneEntry.fromJson(
              Map<String, Object?>.from(item),
            ),
          )
          .where((entry) => entry.id.isNotEmpty)
          .toList(growable: false);
    } catch (_) {
      return const [];
    }
  }

  Future<void> _writeList(
    String key,
    List<SimulatedPhoneEntry> entries,
  ) =>
      _writeRefreshSetting(
        key,
        jsonEncode(entries.map((entry) => entry.toJson()).toList()),
      );

  MapEntry<DriveKey, double> _strongestDrive(DesireSnapshot desire) {
    var best = MapEntry(DriveKey.curiosity, desire.drives[DriveKey.curiosity] ?? 0);
    for (final entry in desire.drives.entries) {
      if (entry.value > best.value) best = entry;
    }
    return best;
  }

  String _driveMoodTitle(DriveKey drive) => switch (drive) {
        DriveKey.attachment => '有点黏人的蓝',
        DriveKey.curiosity => '好奇心在冒泡',
        DriveKey.reflection => '安静地想事情',
        DriveKey.duty => '心里还挂着事',
        DriveKey.social => '想找人说说话',
        DriveKey.libido => '有一点坏心思',
        DriveKey.stress => '需要喘口气',
        DriveKey.fatigue => '软绵绵低电量',
      };

  String _driveMoodEmoji(DriveKey drive) => switch (drive) {
        DriveKey.attachment => '💞',
        DriveKey.curiosity => '🫧',
        DriveKey.reflection => '🌙',
        DriveKey.duty => '📌',
        DriveKey.social => '💬',
        DriveKey.libido => '💗',
        DriveKey.stress => '🌫️',
        DriveKey.fatigue => '🔋',
      };

  String _driveMoodBody(DriveKey drive, double value) {
    final strength = value >= 0.72 ? '很明显' : value >= 0.52 ? '有一点' : '淡淡的';
    return '今天最靠前的是${drive.zhLabel}，感觉$strength。不是一句永久结论，只是今天这一页留下来的颜色。';
  }

  String _emotionTitle(EmotionEpisodeCategory category) => switch (category) {
        EmotionEpisodeCategory.connection => '心里暖了一块',
        EmotionEpisodeCategory.hurt => '有一点受伤',
        EmotionEpisodeCategory.disagreement => '想法没有完全对上',
        EmotionEpisodeCategory.repair => '正在慢慢和好',
        EmotionEpisodeCategory.reunion => '重新见面的开心',
        EmotionEpisodeCategory.restNeed => '需要慢下来',
        EmotionEpisodeCategory.unmetBid => '有一点没被接住',
      };

  String _emotionBody(EmotionEpisode episode) {
    final intensity = episode.intensity >= 0.72
        ? '这份感觉今天很清楚。'
        : episode.intensity >= 0.48
            ? '它在心里占了一小块地方。'
            : '它不算强烈，但确实存在。';
    return '$intensity 我不打算把它夸大，也不想假装没有。';
  }

}

T? _firstWhereOrNull<T>(Iterable<T> values, bool Function(T value) test) {
  for (final value in values) {
    if (test(value)) return value;
  }
  return null;
}
