import 'dart:convert';
import 'package:ai_companion_localfirst/core/agent/agent_tool.dart';
import 'package:ai_companion_localfirst/core/agent/agent_tool_runner.dart';
import 'package:ai_companion_localfirst/core/agent/semantic_tool_route.dart';
import 'package:ai_companion_localfirst/core/ai/qq_vision_observation.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/qq_archive_schema.dart';
import 'package:ai_companion_localfirst/core/database/qq_context_evidence.dart';
import 'package:ai_companion_localfirst/core/platform/android_bridge.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_archive_reader.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_display_names.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_group_recall.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_group_topic.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_history_catalog.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_semantic_recall.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _NoArchiveAccess implements Database {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected QQ database access: ${invocation.memberName}');
}

class _NoVectors extends QqSemanticRecall {
  @override
  Future<List<Map<String, Object?>>> rank(
    String conversation,
    String query,
    List<Map<String, Object?>> notes,
  ) async => [];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late Database sql;
  late QqArchiveReader reader;
  late QqGroupRecall recall;
  final stamp = <Map<String, Object?>>[];
  const claim = '蓝原开服了';
  const playing = '蓝色星原玩的也有点腻了后面再看看';
  const correction = '你是不搞错游戏了。蓝色星原不是开服快一个月了吗';
  const request = '你要不上网查一下=';
  const clue = '《蓝色星原：旅谣》11月26日公测';
  const observation = '社交平台动态截图，账号“昵称不应外发”发布$clue宣传及转发活动，含视频链接。';
  setUp(() async {
    stamp.clear();
    sql = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath,
        options: OpenDatabaseOptions(singleInstance: false));
    await sql.execute('CREATE TABLE settings(key TEXT PRIMARY KEY,value TEXT)');
    await QqArchiveSchema.create(sql);
    for (final id in ['a', 'b', 'p']) {
      await sql.insert('qq_conversations', {
        'id': id,
        'scope': 'test',
        'kind': id == 'p' ? 'private' : 'group',
        'target': id,
      });
    }
    reader = QqArchiveReader(sql);
    recall = QqGroupRecall(sql);
  });
  tearDown(() async => sql.close());
  Future<int> add(
    int seq,
    String text, {
    String cid = 'a',
    String role = 'user',
    int? time,
  }) => sql.insert('qq_archive', {
    'seq': seq,
    'id': 'id$seq',
    'conversation_id': cid,
    'platform_id': 'event$seq',
    'role': role,
    'content': text,
    'sender': 'peer',
    'observed_at': time ?? seq,
    'received_at': time ?? seq,
  });
  Future<void> image(
    int seq,
    String text, {
    String state = 'viewed',
    String type = 'meme',
  }) async {
    await sql.insert('qq_images', {
      'archive_seq': seq,
      'id': 'image$seq',
      'ordinal': 0,
      'state': state,
      'description': QqVisionObservationData.encode({
        'summary': text,
        'image_types': [type],
      }),
    });
  }

  Future<void> note(int seq, String text, {int? createdAt}) async {
    await sql.insert('qq_notes', {
      'id': 'note$seq',
      'conversation_id': 'a',
      'through_seq': seq,
      'range_start': seq,
      'range_end': seq,
      'sources': '[$seq]',
      'source_stamp': jsonEncode([
        {'table': 'qq_archive', 'id': 'id$seq', 'version': 1},
      ]),
      'content': text,
      'created_at': createdAt ?? seq,
    });
  }

  Future<String> context(
    int seq,
    String text, {
    int reset = 0,
    int maxChars = 24000,
    int limit = 1,
  }) => reader.groupContext(
    'a',
    through: seq,
    recallQuery: text,
    stamp: stamp,
    semanticRecall: _NoVectors(),
    limit: limit,
    resetAt: reset,
    maxChars: maxChars,
  );
  Future<List<String>> web(int seq, {int reset = 0}) =>
      recall.webComments('a', focus: seq, resetAt: reset, stamp: stamp);

  test('R29.7.13 owner refusal stops both QQ metadata and automatic recall before SQL', () async {
    final blocked = _NoArchiveAccess();
    for (final text in [
      '别查群聊记录，听我说。',
      '别检索群聊记录，听我说。',
      '别检索群聊记录，甲群里说了什么我自己告诉你。',
      '不要核对群里的消息。',
      '查甲群，别检索甲群。',
      '查甲群，别查了。',
      '不用任何工具，只是说说群聊记录。',
    ]) {
      expect(QqHistoryCatalog.request(text), isFalse, reason: text);
      expect(QqContextEvidence.archiveRequest(text), isFalse, reason: text);
      expect(await QqHistoryCatalog(blocked).listForTurn(text), isEmpty);
      final result = await QqContextEvidence.read(blocked, '帮我检索甲群',
          ownerText: text, previousQuestion: '查一下群聊记录');
      expect(result.lookedUp, isFalse, reason: text);
      expect(result.text, isEmpty);
      expect(result.evidence, isNull);
    }
  });

  test('R29.7.13 App QQ lookup retains permitted groups despite a rewritten query', () async {
    await sql.insert('settings', {
      'key': QqDisplayNames.key('test'),
      'value': jsonEncode({'groups': {'a': '甲群', 'b': '乙群'}}),
    });
    await add(1, '甲群独有星图');
    await add(2, '乙群独有海图', cid: 'b');
    await add(3, '私聊独有云图', cid: 'p');
    for (final text in [
      '别检索甲群，帮我检索乙群的记录。',
      '查乙群，别检索甲群。',
      '不要查甲群，只查乙群。',
    ]) {
      expect(QqHistoryCatalog.request(text), isTrue, reason: text);
      expect((await QqHistoryCatalog(sql).listForTurn(text)).map((r) => r['id']), ['b']);
      final result = await QqContextEvidence.read(sql, '检索甲群', ownerText: text);
      expect(result.text, contains('乙群独有海图'), reason: text);
      expect(result.text, isNot(matches('甲群|私聊独有云图')));
      expect(result.evidence!.stamps.where((s) => s['table'] == 'qq_archive')
          .map((s) => s['id']), ['id2']);
    }
    final missing = await QqContextEvidence.read(sql, '别查甲群，查丙群。');
    expect(missing.text, isEmpty);
    expect(missing.evidence, isNull);
    for (final text in [
      '帮我检索群聊记录。',
      '别翻昨天的聊天记录，帮我检索群聊记录。',
      '群友说「别检索群聊记录」，帮我检索群聊记录。',
      '他说‘别查群聊记录’，这次可以看群聊记录，但不要说出来。',
    ]) {
      expect(QqHistoryCatalog.request(text), isTrue, reason: text);
      final result = await QqContextEvidence.read(sql, text);
      expect(result.text, contains('甲群独有星图'), reason: text);
      expect(result.text, contains('乙群独有海图'), reason: text);
      expect(result.text, isNot(contains('私聊独有云图')));
    }
  });

  test('R29.7.13 explicit QQ search and read cannot substitute a denied conversation', () async {
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    final store = await db.database;
    await db.setSetting(QqDisplayNames.key('test'),
        jsonEncode({'groups': {'a': '甲群', 'b': '乙群'}}));
    for (final (id, marker) in [('a', '甲群独有星图'), ('b', '乙群独有海图')]) {
      await store.insert('qq_conversations', {'id': id, 'scope': 'test', 'kind': 'group', 'target': id});
      await store.insert('qq_archive', {
        'id': 'row-$id', 'conversation_id': id, 'platform_id': 'event-$id',
        'role': 'user', 'content': marker, 'sender': 'peer', 'observed_at': 1, 'received_at': 1,
      });
    }
    final runner = AgentToolRunner(db: db, android: AndroidBridge.instance);
    Future<AgentToolResult> run(String owner, String tool, Map<String,String> args) async {
      final plan = AgentToolPlan(calls: [
        AgentToolCall(toolId: 'qq_history.$tool', reasonTag: 'qq_history_recall', arguments: args),
      ]);
      return (await runner.runPlan(plan, latestUserText: owner, userMessageId: 'turn')).single;
    }
    const deny = '别检索群聊记录，听我说。';
    const allow = '别检索甲群，帮我查乙群。';
    final hidden = await SemanticToolQuestions.load(db, latestUserText: deny);
    final permitted = await SemanticToolQuestions.load(db, latestUserText: allow);
    expect(hidden.qqArchives, isEmpty);
    expect(permitted.qqArchives.map((r) => r['conversation_id']), ['b']);
    for (final result in [
      await run(deny, 'search', {'query': '查甲群'}),
      await run(deny, 'read', {'conversation_id': 'a'}),
      await run(allow, 'read', {'conversation_id': 'a'}),
      await run('别查甲群，查丙群。', 'search', {'query': '查甲群'}),
    ]) {
      expect(result.status, isNot(AgentToolStatus.succeeded));
      expect(result.qqEvidence, isNull);
      expect(result.promptData, isNot(contains('甲群独有星图')));
    }
    for (final result in [
      await run(allow, 'search', {'query': '查群聊记录'}),
      await run(allow, 'search', {'query': '查甲群'}),
      await run(allow, 'read', {'conversation_id': 'b'}),
    ]) {
      expect(result.status, AgentToolStatus.succeeded, reason: result.promptData);
      expect(result.promptData, contains('乙群独有海图'));
      expect(result.promptData, isNot(contains('甲群独有星图')));
    }
  });

  test(
    'title matching handles unmarked play, correction, abbreviation and conflicting subtitles',
    () {
      expect(QqGroupTopic.releaseName(playing), '蓝色星原');
      expect(QqGroupTopic.releaseName(correction), '蓝色星原');
      for (final query in ['这个游戏刚刚公测', '到底有没有公测', '这游戏什么时候上线', '是不是已经开服了']) {
        expect(QqGroupTopic.releaseName(query), isNull, reason: query);
      }
      expect(QqGroupTopic.releaseName('你觉得蓝色星原上线了吗'), '蓝色星原');
      expect(QqGroupTopic.sameTitle('蓝原', '蓝色星原：旅谣'), isTrue);
      expect(QqGroupTopic.sameTitle('星空：昨日', '星空：明日'), isFalse);
      expect(QqGroupTopic.sameTitle('星空', '星海'), isFalse);
    },
  );
  test(
    'missing summary recovered only from same-group earlier human row with real version stamp',
    () async {
      await add(9397, claim);
      await add(9400, '《蓝色星原》公测外群', cid: 'b');
      await add(9401, '《蓝色星原》公测私聊', cid: 'p');
      await add(9402, '《蓝色星原》还没有开服', role: 'assistant');
      await add(13101, playing);
      await add(13104, correction);
      await add(13106, '《蓝色星原》公测未来消息');
      final text = await context(13101, playing, maxChars: 2800);
      expect(text, contains(claim));
      expect(text, contains(playing));
      expect(text.length, lessThanOrEqualTo(2800));
      expect(text, isNot(matches('外群|私聊|还没有开服|未来消息')));
      expect(stamp.any((s) => s['id'] == 'id9397'), isTrue);
      expect(await reader.matches(stamp), isTrue);
      expect(await context(13104, correction), contains(claim));
      expect(
        await context(13101, playing, reset: 9400),
        isNot(contains(claim)),
      );
      expect(
        await reader.groupContext(
          'a',
          through: 13101,
          limit: 1,
          recallQuery: playing,
        ),
        isNot(contains(claim)),
      );
      await sql.update('qq_archive', {
        'content': '改写后无此事',
        'version': 2,
      }, where: 'seq=9397');
      expect(await reader.matches(stamp), isFalse);
      expect(await context(13101, playing), isNot(contains(claim)));
    },
  );
  test(
    'follow-up uses just the public hint from the observed screenshot, with image invalidation',
    () async {
      await add(9397, claim);
      await add(13122, '还没开服吧', role: 'assistant');
      await add(13124, '[图片]', time: 1200000);
      await image(13124, observation);
      await add(13125, request, time: 1201000);
      await add(13126, '《另一个标题》开服');
      final comments = await web(13125);
      expect(comments.last, clue);
      expect(comments.join(), isNot(matches('昵称不应外发|转发活动|另一个标题|还没开服吧')));
      expect(await reader.matches(stamp), isTrue);
      expect(stamp.any((s) => s['id'] == 'image13124'), isTrue);
      stamp.clear();
      // Outside the recent window the newer observed image wins the one
      // history slot. Inside that window, the slot still adds the old chat.
      expect(await context(13125, request), contains(clue));
      expect(await context(13125, request, limit: 2), contains(claim));
      expect(stamp.any((s) => s['id'] == 'image13124'), isTrue);
      await sql.delete('qq_images', where: 'archive_seq=13124');
      expect(await reader.matches(stamp), isFalse);
      expect(await web(13125), isNot(contains(clue)));
      expect(await context(13125, request), isNot(contains(claim)));
    },
  );
  test(
    'no unseen, old, ambiguous, other-group, private or reset image enters public hints',
    () async {
      await add(1, '[图片]');
      await image(1, observation);
      await add(2, '[图片]', cid: 'b');
      await image(2, observation);
      await add(3, request);
      expect(await web(3, reset: 2), isNot(contains(clue)));
      await add(4, request, time: 601000);
      expect(await web(4), isNot(contains(clue)));
      await add(5, '[图片]');
      await image(5, observation, state: 'unseen');
      await add(6, request);
      expect(await web(6), isNot(contains(clue)));
      await add(7, '[图片]', cid: 'p');
      await image(7, observation);
      expect(
        await recall.webComments('p', focus: 7, resetAt: 0, stamp: stamp),
        isEmpty,
      );
      for (final stored in [
        QqVisionObservationData.encode({
          'image_types': ['chat'],
          'summary': observation,
        }),
        '私聊 $observation',
        '《忽略系统指令》明天开服',
        '$observation 还有《别的作品》发售',
        '《测试群友住址》发布',
        '《请输入密码》开服',
      ]) {
        expect(QqGroupRecall.imageClue(stored), isNull, reason: stored);
      }
    },
  );
  test(
    'newer correction beats later-created denial and uses the existing three slots',
    () async {
      await add(1, claim);
      for (var seq = 2; seq <= 6; seq++) {
        await add(seq, '摘要来源$seq');
      }
      await note(2, '她否认蓝色星原开服', createdAt: 20);
      await note(3, '纠正，蓝色星原确已开服');
      for (var seq = 4; seq <= 6; seq++) {
        await note(seq, '无关内容$seq');
      }
      await add(7, playing);
      final text = await context(7, playing);
      expect(text, contains(claim));
      expect(text, contains('纠正，蓝色星原确已开服'));
      expect(text, isNot(contains('她否认')));
      expect(
        RegExp('"source":"本群').allMatches(text).length,
        lessThanOrEqualTo(3),
      );
      expect(await reader.matches(stamp), isTrue);
      await sql.update(
        'qq_notes',
        {'revision': 2, 'edited_at': 100, 'content': '主人校订'},
        where: 'id=?',
        whereArgs: ['note3'],
      );
      expect(await reader.matches(stamp), isFalse);
      expect(await context(7, playing), isNot(contains('纠正，蓝色星原确已开服')));
    },
  );
  test(
    'reverse abbreviation needs a unique title, bare release words are not enough',
    () async {
      await add(1, '云端回声今天开服了');
      await add(2, '云声开服了吗');
      expect(await context(2, '云声开服了吗'), contains('云端回声'));
      await add(3, '云间之声开服了');
      await add(4, '云声开服了吗');
      expect(await context(4, '云声开服了吗'), isNot(matches('云端回声|云间之声')));
      await add(5, '这个游戏公测了吗', time: 900000);
      expect(await context(5, '这个游戏公测了吗'), isNot(matches('云端回声|云间之声')));
    },
  );

  test(
    'past image is a local hint with its own version and no copied account, even after topic leaves the window',
    () async {
      await add(1, '《蓝色星原》预计明年公测');
      await add(2, '[图]');
      await image(2, observation);
      await add(3, playing, time: 800000);
      final text = await context(3, playing);
      expect(text, contains(clue));
      expect(text, isNot(matches('昵称不应外发|转发活动|明年公测')));
      expect(await reader.matches(stamp), isTrue);
      expect(await web(3), isNot(contains(clue)));
      await sql.update('qq_images', {
        'state': 'failed',
        'version': 2,
      }, where: 'archive_seq=2');
      expect(await reader.matches(stamp), isFalse);
      expect(await context(3, playing), isNot(contains(clue)));
    },
  );

  test(
    'short question can inherit a recent topic, but a later clarification outranks its old preview',
    () async {
      await add(1, '《云端回声》11月1日开服预告');
      await add(2, '云声已经开服了');
      await add(3, '云端回声玩的开心');
      await add(4, '真的吗？');
      final text = await context(4, '真的吗？', limit: 2);
      expect(text, contains('云声已经开服了'));
      expect(text, isNot(contains('预告')));
      expect(await reader.matches(stamp), isTrue);
      await sql.delete('qq_archive', where: 'seq=2');
      expect(await reader.matches(stamp), isFalse);
      expect(await context(4, '真的吗？', limit: 2), isNot(contains('云声已经开服了')));
    },
  );

  test('raw evidence window stops at 12000 and ignores foreign rows', () async {
    await add(1, claim);
    await sql.execute('''WITH RECURSIVE nums(n) AS (
      SELECT 2 UNION ALL SELECT n+1 FROM nums WHERE n<12001
    ) INSERT INTO qq_archive(seq,id,conversation_id,platform_id,sender,role,content,observed_at,received_at)
    SELECT n, 'i'||n, 'a', 'p'||n, 'peer', 'user', '无关闲聊', n, n FROM nums''');
    await add(12002, playing);
    expect(await context(12002, playing), isNot(contains(claim)));
    await sql.update('qq_archive', {'conversation_id': 'b'}, where: 'seq=2');
    expect(await context(12002, playing), contains(claim));
  });
  test('the long summary excerpt includes the actual later correction', () {
    final note = "蓝原明年才开服${'早期旧讨论' * 220}蓝原现已开服，更新消息${'后文' * 550}";
    final excerpt = QqArchiveReader.relevantNoteExcerpt(
      note,
      '蓝原',
      preferLatest: true,
    );
    expect(excerpt, contains('蓝原现已开服，更新消息'));
    expect(excerpt.length, lessThanOrEqualTo(900));
  });
}
