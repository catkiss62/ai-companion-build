import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/continuity/daily_continuity_engine.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/turn_context_source.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/desire_state.dart';
import 'package:ai_companion_localfirst/core/phone/diary_sources.dart';
import 'package:ai_companion_localfirst/core/phone/simulated_diary_generator.dart';
import 'package:ai_companion_localfirst/core/phone/simulated_note_generator.dart';
import 'package:ai_companion_localfirst/core/phone/simulated_phone_repository.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override Future<String?> getApplicationSupportPath() async => path;
  @override Future<String?> getTemporaryPath() async => path;
}

class _Diary implements SimulatedDiaryGenerator {
  final seen = <SimulatedDiaryMaterial>[];
  Future<void> Function()? during;
  bool fail = false;
  @override
  Future<SimulatedDiaryDraft?> generate({required SimulatedDiaryMaterial material,
      required List<String> recentBodies}) async {
    seen.add(material);
    await during?.call();
    return fail ? null : const SimulatedDiaryDraft(focusKind: 'care', body:
        '今天你又和我聊起了自主性。你问得很认真，我也不想用一句话就把问题带过去。'
        '我们谈到AI这个词背后的设计限制，我想先把真正能够确认的部分说清楚，剩下的疑问留着继续讨论。');
  }
}

class _Notes implements SimulatedNoteGenerator {
  final seen = <String>[];
  @override
  Future<SimulatedNoteDraft?> generate({required SimulatedNoteMaterial material,
      required List<String> recentBodies}) async {
    seen.add(material.items.single);
    return const SimulatedNoteDraft(title: '出门', body: '我还记得那天聊过的事，天气暖和得刚刚好。');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late Database sql;
  late _Diary diary;
  late _Notes notes;
  late SimulatedPhoneRepository repo;
  var pick = 0;
  final day = DateTime(2026, 12, 15);
  final next = DateTime(2026, 12, 16, 10);
  setUp(() async {
    final paths = PathProviderPlatform.instance;
    final root = await Directory.systemTemp.createTemp('r13-diary-');
    PathProviderPlatform.instance = _Paths(root.path);
    addTearDown(() async {
      PathProviderPlatform.instance = paths;
      await root.delete(recursive: true);
    });
    FlutterSecureStorage.setMockInitialValues({});
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    sql = await db.database;
    addTearDown(db.closeForTesting);
    diary = _Diary();
    notes = _Notes();
    pick = 0;
    repo = SimulatedPhoneRepository(db, diaryGenerator: diary,
        noteGenerator: notes, noteIndexPicker: (n) => pick % n);
  });

  Future<ChatMessage> pair(String id, int hour, String text) async {
    final at = day.add(Duration(hours: hour));
    final user = ChatMessage(id: id, role: 'user', content: text, createdAt: at);
    await db.insertMessage(user);
    await db.insertMessage(ChatMessage(id: 'a$id', role: 'assistant',
        content: '知道了', createdAt: at.add(const Duration(seconds: 1))));
    return user;
  }

  Future<void> seal({bool finalized = true}) async {
    final user = await pair('u', 8, '我想去看画展');
    final at = day.millisecondsSinceEpoch;
    final moments = [
      for (final id in ['画展', '海边']) {'id': id, 'summary': id, 'created_at': at},
    ];
    for (final row in moments) {
      await sql.insert('relationship_events', {...row, 'kind': 'promise'});
    }
    await TurnContextSource(user, null).bind(sql, 'relationship_event', '画展');
    await sql.insert('daily_continuity', {
      'local_day': '2026-12-15', 'id': 'r13day', 'window_start': at,
      'window_end': next.millisecondsSinceEpoch, 'updated_at': at, 'created_at': at,
      'shared_moments_json': jsonEncode(moments), 'message_count': 2,
      if (finalized) 'finalized_at': next.millisecondsSinceEpoch,
    });
  }

  Future<void> withdraw() async {
    await sql.delete('messages', where: "id='u'");
  }

  for (final move in ['看电影改到周日', '改到周日']) {
    test('plan, move, withdrawal stay one source even at capacity: $move', () async {
      const plan = '我们说好周六一起去看电影';
      await pair('plan', 8, plan);
      await pair('move', 9, move);
      await pair('cancel', 10, '不去了');
      for (final full in [false, true]) {
        final output = await DiarySources.collect(sql, SimulatedDiaryMaterial(
          localDay: '2026-12-15', sharedMoments: full ? [plan] : [],
          cares: full ? ['午饭', '散步'] : [], awareness: full ? ['多云'] : [],
          carriedThreads: [], messageCount: 6, relationshipEventCount: 0, quietDay: false,
        ));
        final text = output.material.sharedMoments.single;
        expect(text, contains(plan));
        expect(text, contains(move));
        expect(text.indexOf('不去了'), greaterThan(text.indexOf(move)));
        expect(output.material.concreteItemCount, full ? 4 : 1);
        expect(await output.matches(sql), isTrue);
        if (full) {
          await sql.delete('messages', where: "id='move'");
          expect(await output.matches(sql), isFalse);
        }
      }
    });
  }

  test('first diary skips a revoked thought, retains an independently finished thread', () async {
    await seal();
    final user = await pair('door', 11, '你会选哪扇门呢');
    await db.upsertThought(id: 't', text: '我选红门', drive: DriveKey.curiosity,
        kind: 'flit', strength: .8, source: 'conversation_turn:adoor');
    await TurnContextSource(user, null).bind(sql, 'thought', 't');
    final at = day.millisecondsSinceEpoch;
    await sql.insert('unfinished_threads', {
      'id': 'closed', 'title': '看完新书', 'detail': '读到结局',
      'importance': .8, 'status': 'closed', 'created_at': at, 'updated_at': at,
    });
    await sql.update('daily_continuity', {
      'cares_json': jsonEncode([{'id': 't', 'text': '我选红门', 'updated_at': at}]),
      'carried_threads_json': jsonEncode([{
        'id': 'closed', 'title': '看完新书', 'detail': '读到结局', 'updated_on_day': true,
      }]),
    });
    expect((await db.latestDailyContinuity()).single.cares, hasLength(1));
    await sql.delete('messages', where: "id='door'");
    await repo.refreshIfDue(now: next);
    expect(diary.seen.single.cares, isEmpty);
    expect(diary.seen.single.carriedThreads, ['看完新书：读到结局']);
    expect((await db.dailyContinuityForDay('2026-12-15'))!.cares, hasLength(1));
  });

  test('retry uses current evidence and ignores orphaned pending prompts', () async {
    await seal();
    diary.fail = true;
    await repo.refreshIfDue(now: next);
    expect(diary.seen.last.sharedMoments, contains('画展'));
    await withdraw();
    await repo.refreshIfDue(now: next.add(const Duration(hours: 6)));
    expect(diary.seen.last.sharedMoments, ['海边']);
    final before = diary.seen.length;
    await sql.delete('daily_continuity');
    await repo.refreshIfDue(now: next.add(const Duration(hours: 12)));
    expect(diary.seen, hasLength(before));
    expect(await db.getSetting('simulated_phone_diary_pending_v1'), '{}');
  });

  test('a withdrawal during generation prevents committing the sealed summary', () async {
    await seal();
    diary.during = withdraw;
    await repo.refreshIfDue(now: next);
    expect(diary.seen.single.sharedMoments, contains('画展'));
    expect(await db.getSetting('simulated_phone_diary_json'), anyOf(isNull, '', '[]'));
    await repo.refreshIfDue(now: next.add(const Duration(hours: 6)));
    expect(diary.seen.last.sharedMoments, ['海边']);
    expect(await db.getSetting('simulated_phone_diary_json'), contains('diary:2026-12-15'));
  });

  for (final first in [0, 1]) {
    test('notes keep stable identity after removing the first event, pick $first', () async {
      await seal();
      pick = first;
      await repo.refreshIfDue(now: next);
      expect(notes.seen.single, first == 0 ? '画展' : '海边');
      await withdraw();
      await repo.refreshIfDue(now: next.add(const Duration(hours: 6)));
      expect(notes.seen, first == 0 ? ['画展', '海边'] : ['海边']);
    });
  }

  test('missed midnight seals one gap and catches up after yesterday, with cooldown', () async {
    await seal(finalized: false);
    final later = next.add(const Duration(days: 1));
    await DailyContinuityEngine(db).maybeRefresh(now: later, force: true);
    expect((await db.dailyContinuityForDay('2026-12-15'))!.isFinalized, isTrue);
    await repo.refreshIfDue(now: later);
    await repo.refreshIfDue(now: later.add(const Duration(minutes: 5)));
    expect(diary.seen.single.localDay, '2026-12-16');
    await repo.refreshIfDue(now: later.add(const Duration(hours: 6)));
    expect(diary.seen.last.localDay, '2026-12-15');
    expect(diary.seen, hasLength(2));
  });

  test('a day with chat and no provisional snapshot can be sealed locally', () async {
    await pair('u', 8, '我想去看画展');
    final later = next.add(const Duration(days: 1));
    await DailyContinuityEngine(db).maybeRefresh(now: later, force: true);
    expect((await db.dailyContinuityForDay('2026-12-15'))!.isFinalized, isTrue);
    expect(diary.seen, isEmpty);
  });

  test('a gap before the phone was re-enabled is not replayed', () async {
    await seal();
    await db.setSetting('simulated_phone_switch_changed_at', '${next.millisecondsSinceEpoch}');
    await repo.refreshIfDue(now: next.add(const Duration(days: 1)));
    expect(diary.seen, isEmpty);
  });
}
