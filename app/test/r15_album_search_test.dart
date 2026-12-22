import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/agent/agent_tool.dart';
import 'package:ai_companion_localfirst/core/agent/agent_tool_runner.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/phone/companion_album_agent_reader.dart';
import 'package:ai_companion_localfirst/core/platform/android_bridge.dart';
import 'package:ai_companion_localfirst/core/storage/companion_album_storage.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
  @override
  Future<String?> getTemporaryPath() async => path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late CompanionAlbumAgentReader reader;
  late PathProviderPlatform previous;
  late Directory tmp;

  setUp(() async {
    previous = PathProviderPlatform.instance;
    tmp = await Directory.systemTemp.createTemp('album-search');
    PathProviderPlatform.instance = _Paths(tmp.path);
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    reader = CompanionAlbumAgentReader(db: db, secureConfig: SecureConfig.instance);
  });
  tearDown(() async {
    await db.closeForTesting();
    PathProviderPlatform.instance = previous;
    await tmp.delete(recursive: true);
  });

  Map<String, Object?> row(String id, String summary, int savedAt,
      {String state = 'saved', String tag = 'self_image', int nsfw = 0}) => {
    'id': id, 'source_id': id, 'source_kind': 'fixture',
    'vision_summary': summary, 'title': '相册记录', 'nsfw': nsfw,
    'created_at': savedAt, 'updated_at': savedAt, 'saved_at': savedAt,
    'lifecycle_state': state, 'unread': 1, 'thumbnail_path': 'thumbnails/$id.png',
    'user_tags_json': jsonEncode([tag]),
  };

  Future<AgentToolResult> send(String query) async {
    final runner = AgentToolRunner(db: db, android: AndroidBridge.instance);
    return (await runner.runPlan(
      AgentToolPlan(calls: [
        AgentToolCall(toolId: 'album.image_send', arguments: {'query': query},
            reasonTag: 'explicit_request'),
      ]),
      userMessageId: 'u', assistantMessageId: 'a',
      latestUserText: '把你相册里的${query}照片发给我',
    )).single;
  }

  test('one category hit cannot substitute for the place or subject', () async {
    final sql = await db.database;
    await sql.insert('companion_album_candidates', {
      ...row('rain', '雨天窗边的插画', 1), 'ai_reason': '和雪山不一样',
    });
    expect((await reader.ranked(query: '雪山的自拍')).single.item.id, 'rain');
    final wrong = await send('雪山的自拍');
    expect(wrong.status, AgentToolStatus.noResult);
    expect(wrong.attachments, isEmpty);
    expect(await reader.selectForSend('随便发一张雪山的自拍'), isNull);
    expect((await reader.selectForSend('雨天窗边的插画'))?.id, 'rain');
    expect((await reader.selectForSend('任意安全图片'))?.id, 'rain');
    await sql.insert('companion_album_candidates',
        row('mountain', '雪山远景', 2, tag: 'landscape'));
    expect(await reader.selectForSend('雪山的自拍'), isNull);
    expect((await reader.selectForSend('雪山的风景'))?.id, 'mountain');
  });

  test('both read and send can retrieve a unique old image beyond 500 newer records', () async {
    final sql = await db.database;
    const table = 'companion_album_candidates';
    final batch = sql.batch();
    for (var i = 0; i < 520; i++) {
      batch.insert(table, row('a-$i', '窗边', i + 2));
    }
    batch.insert(table, row('z-old', '雪山下的照片', 1));
    batch.insert(table, row('z-hidden', '雪山的自拍', 800, nsfw: 1));
    batch.insert(table, row('z-deleted', '雪山的自拍', 900, state: 'soft_deleted'));
    await batch.commit(noResult: true);
    final ranked = await reader.ranked(query: '雪山的自拍', tag: 'self_image');
    expect(ranked, hasLength(5));
    expect(ranked.first.item.id, 'z-old');
    expect((await reader.selectForSend('随便发一张'))?.id, 'a-519');

    final path = await CompanionAlbumStorage(db: db).fileFor('thumbnails/z-old.png');
    await path.parent.create(recursive: true);
    await path.writeAsBytes(base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAFklEQVR4nGP8//8/AwMDEwMDAwMDAwAkBgMB/DXemwAAAABJRU5ErkJggg==',
    ));
    final sent = await send('雪山的自拍');
    expect(sent.status, AgentToolStatus.succeeded, reason: sent.errorCode);
    expect(sent.attachments.single.source, 'assistant_album_image:z-old');
    expect(sent.terminalCommitPending, isTrue);
    expect((await sql.query(table, columns: ['unread'], where: "id='z-old'")).single['unread'], 1);

    // Equally good matches at opposite ends of the primary-key range are
    // still ambiguous, regardless of which page happened to be read first.
    await sql.insert(table, row('0-tie', '雪山下的照片', 22));
    expect(await reader.selectForSend('雪山的自拍'), isNull);
  });
}
