import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/wishes/companion_wish.dart';
import 'package:ai_companion_localfirst/core/wishes/wish_engine.dart';
import 'package:ai_companion_localfirst/core/wishes/wish_store.dart';
import 'package:ai_companion_localfirst/core/models/message_attachment.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sqflite_common/sqflite_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  test('AUD8 repeated ready calls and imported old default', () async {
    final sqls = <String>[];
    final factory = SqfliteDatabaseFactoryLogger(
      databaseFactoryFfi,
      options: SqfliteLoggerOptions(log: (event) {
        if (event is SqfliteLoggerSqlEvent) {
          sqls.add(event.sql.trimLeft().toUpperCase());
        }
      }),
    );
    final db = await AppDatabase.createForTesting(factory);
    addTearDown(db.closeForTesting);
    final handle = await db.database;
    Future<Object?> edits() async =>
        (await handle.rawQuery('SELECT total_changes() AS n')).single['n'];
    Future<void> probe(String phase, int times) async {
      final before = await edits();
      sqls.clear();
      for (var i = 0; i < times; i++) {
        await db.ensureReady();
      }
      final counts = <String, int>{};
      for (final sql in sqls) {
        final key = sql.split(RegExp(r'\s+')).first;
        counts[key] = (counts[key] ?? 0) + 1;
      }
      final n = sqls.length;
      final after = await edits();
      print('AUD8 wake29 $phase repeats=$times sql=$n byVerb=$counts changes=$before->$after');
    }
    await probe('first', 1);
    await probe('repeat', 1);
    await probe('replay', 24);
    await db.setSetting('tts_replacements_json', '{"Yuki":"有希"}');
    await probe('legacyExact', 1);
    expect(await db.getSetting('tts_replacements_json'), contains('DeepSeek'));
    await db.setSetting('tts_replacements_json', '{"Yuki":"我的词"}');
    await probe('customized', 1);
    expect(await db.getSetting('tts_replacements_json'), '{"Yuki":"我的词"}');
  });
  test(
    'unchanged source reads stay bounded and revised old evidence still reaches review',
    () async {
      int selects = 0;
      final factory = SqfliteDatabaseFactoryLogger(
        databaseFactoryFfi,
        options: SqfliteLoggerOptions(
          log: (event) {
            if (event is SqfliteLoggerSqlEvent &&
                event.sql.toUpperCase().startsWith('SELECT '))
              selects++;
          },
        ),
      );
      final db = await AppDatabase.createForTesting(factory);
      addTearDown(db.closeForTesting);
      final at = DateTime.now().subtract(const Duration(hours: 4));
      final store = WishStore(db);
      await store.initialize();
      final w = CompanionWish(
        id: 'w',
        goal: '看看阳台的向日葵',
        criterion: '看到花瓣的颜色',
        reason: '春天',
        route: 'user',
        completionKind: 'user_visual',
        createdAt: at.subtract(const Duration(days: 2)),
        updatedAt: at,
        deadline: at.add(const Duration(hours: 8)),
      );
      expect(
        await store.save(
          [w],
          expected: (await db.getSetting(WishStore.stateKey))!,
          fence: (await db.captureBrainWorkFence())!,
        ),
        isTrue,
      );
      for (int i = 0; i < 64; i++) {
        await db.insertMessage(
          ChatMessage(
            id: 'u$i',
            role: 'user',
            content: '聊聊花草，第$i条记录',
            createdAt: at.subtract(Duration(minutes: 64 - i)),
          ),
        );
      }
      await db.setSetting(
        WishEngine.generationKey,
        '${at.millisecondsSinceEpoch}',
      );
      int calls = 0;
      Map<String, Object?> lastReview = {};
      final engine = WishEngine(
        db,
        reviewer: (m) async {
          calls++;
          lastReview = m;
          return {
            'updates': [
              {
                'id': 'w',
                'state': 'unchanged',
                'reason_code': 'no_new_evidence',
                'evidence_ids': [],
              },
            ],
          };
        },
      );
      selects = 0;
      await engine.maybeRefresh(now: at);
      final cold = selects;
      expect(calls, 1);
      selects = 0;
      await engine.maybeRefresh(now: at.add(const Duration(hours: 3)));
      final a = selects;
      selects = 0;
      await engine.maybeRefresh(
        now: at.add(const Duration(hours: 3, minutes: 1)),
      );
      final b = selects;
      // The +545 implementation issued 713 SELECTs for each of
      // these two unchanged heartbeats with the same 64-message archive.
      expect(calls, 1);
      print('AUD8 wish64 cold=$cold a=$a b=$b reviews=$calls');
      expect(a, lessThan(100));
      expect(b, lessThan(100));
      expect(cold, greaterThan(a));

      final oldTime = at.subtract(const Duration(minutes: 64));
      await db.insertMessage(ChatMessage(id: 'u0', role: 'user',
        content: '愿望里阳台的向日葵改成了红色花瓣', createdAt: oldTime));
      await engine.maybeRefresh(now: at.add(const Duration(hours: 3, minutes: 2)));
      expect(calls, 2);
      expect(lastReview.toString(), contains('红色花瓣'));

      // Late attachment enrichment must also be observed if the parent
      // message's id, timestamp and ingestion sequence stay identical.
      final sql = await db.database;
      final photo = MessageAttachment(id: 'late-photo', messageId: 'u0', kind: 'image',
        originalPath: '', thumbnailPath: '', mimeType: 'image/jpeg', byteSize: 4,
        width: 1, height: 1, source: 'gallery', createdAt: oldTime,
        visionStatus: 'completed', visionSummary: '白色花瓣上有七颗露珠');
      await sql.insert('message_attachments', photo.toDb());
      await engine.maybeRefresh(now: at.add(const Duration(hours: 6)));
      expect(calls, 3);
      expect(lastReview.toString(), contains('白色花瓣上有七颗露珠'));

      await engine.maybeRefresh(now: at.add(const Duration(hours: 8)));
      expect((await store.load()).single.state, 'expired');
    },
  );
}
