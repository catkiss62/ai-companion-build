import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/conversation_source_store.dart';
import 'package:ai_companion_localfirst/core/rules/rule_layer_content_immersive.dart';
import 'package:ai_companion_localfirst/core/storage/message_attachment_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _LegacyStorage extends MessageAttachmentStorage {
  _LegacyStorage(this.root);
  final Directory root;

  @override
  Future<Directory> get rootDirectory async => root;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late Database sql;

  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(() => db.closeForTesting());
    sql = await db.database;
  });

  Future<void> seedRooms() async {
    for (final id in ['old', 'custom']) {
      await sql.insert('immersive_rooms', {
        'id': id, 'title': id, 'created_at': 1, 'updated_at': 1,
        'novel_rules': id == 'old' ? legacyImmersiveDefaultRoomNovelRulesV0397 : 'custom',
      });
    }
  }

  Future<String> rules(String id) async =>
      (await sql.query('immersive_rooms', columns: ['novel_rules'],
          where: 'id = ?', whereArgs: [id])).single['novel_rules'] as String;

  test('steady readiness skips existing defaults but repairs missing keys', () async {
    await db.ensureReady();
    await db.setSetting('chat_panel_opacity', '0.91');
    // Even INSERT OR IGNORE invokes BEFORE INSERT. A no-op write still fails.
    await sql.execute("""
      CREATE TRIGGER reject_default_reseed BEFORE INSERT ON settings
      WHEN NEW.key IN ('chat_panel_opacity', 'local_legacy_rules_checked_v1')
      BEGIN SELECT RAISE(ABORT, 'repeated startup writes'); END
    """);
    await db.ensureReady();
    await sql.delete('settings', where: "key = 'chat_typewriter_ms'");
    await db.setSetting('chat_temperature', '2');
    await db.setSetting('model', 'gemini-3.7-flash');
    await db.setSetting('tts_replacements_json', '{"Yuki":"有希"}');
    await db.ensureReady();
    expect(await db.getSetting('chat_panel_opacity'), '0.91');
    expect(await db.getSetting('chat_typewriter_ms'), '48');
    expect(await db.getSetting('chat_temperature'), isNull);
    expect(await db.getSetting('model'), await db.getSetting('deepseek_model'));
    expect(await db.getSetting('tts_replacements_json'), '{"token":"拖肯","DeepSeek":"地铺C咳"}');
  });

  test('a restore cannot inherit startup proof or overwrite custom defaults', () async {
    const proof = 'local_legacy_rules_checked_v1';
    await db.ensureReady();
    expect(await db.getSetting(proof), '1');
    await seedRooms();
    await db.setSetting('tts_replacements_json', '{"Yuki":"my voice"}');
    final archive = jsonDecode(jsonEncode(await db.exportAll())) as Map<String, dynamic>;
    final settings = (archive['tables'] as Map)['settings'] as List;
    expect(settings.where((row) => row['key'] == proof), isEmpty);
    settings.add({'key': proof, 'value': '1'});
    await db.importAll(archive);
    expect(await db.getSetting(proof), isNull);
    await db.ensureReady();
    expect(await db.getSetting(proof), '1');
    expect(await rules('old'), immersiveDefaultRoomNovelRules);
    expect(await rules('custom'), 'custom');
    expect(await db.getSetting('tts_replacements_json'), '{"Yuki":"my voice"}');
  });

  test('upgrade failures leave no proof and the next readiness check retries', () async {
    await seedRooms();
    await sql.execute("""
      CREATE TRIGGER reject_upgrade BEFORE INSERT ON settings
      WHEN NEW.key = 'local_legacy_rules_checked_v1'
      BEGIN SELECT RAISE(ABORT, 'interrupted upgrade'); END
    """);
    await expectLater(db.ensureReady(), throwsA(isA<DatabaseException>()));
    expect(await db.getSetting('local_legacy_rules_checked_v1'), isNull);
    expect(await rules('old'), legacyImmersiveDefaultRoomNovelRulesV0397);
    await sql.execute('DROP TRIGGER reject_upgrade');
    await db.ensureReady();
    expect(await db.getSetting('local_legacy_rules_checked_v1'), '1');
    expect(await rules('old'), immersiveDefaultRoomNovelRules);
    expect(await rules('custom'), 'custom');
  });

  test('only gaps are indexed and repaired above both sequence ceilings', () async {
    const key = ConversationSourceStore.sequenceKey;
    await sql.rawInsert("""
      INSERT INTO messages(id,role,content,created_at,source_ingest_seq)
      VALUES ('old','user','one',4,12), ('b','user','two',1,0),
        ('a','user','three',1,-1), ('c','user','four',2,0)
    """);
    await db.setSetting(key, '20');
    await db.setSetting('conversation_summary_scan_state_v1', '{"scan_seq":30}');
    await sql.transaction((txn) => ConversationSourceStore.initializeSequences(txn));
    expect(await db.getSetting(key), '33');
    final rows = await sql.query('messages', columns: ['id', 'source_ingest_seq']);
    expect({for (final row in rows) row['id']: row['source_ingest_seq']},
        {'old': 12, 'a': 31, 'b': 32, 'c': 33});
    final plan = await sql.rawQuery('EXPLAIN QUERY PLAN SELECT id FROM messages '
        'WHERE source_ingest_seq <= 0 ORDER BY created_at ASC, id ASC');
    expect(plan.toString(), contains('idx_message_missing_source_seq'));
    Future<int> changes() async =>
        (await sql.rawQuery('SELECT total_changes()')).single.values.first as int;
    final before = await changes();
    await sql.transaction((txn) => ConversationSourceStore.initializeSequences(txn));
    expect(await changes(), before);
    await db.setSetting(key, '99');
    await sql.transaction((txn) => ConversationSourceStore.initializeSequences(txn));
    expect(await db.getSetting(key), '99');
  });

  test('legacy cleanup protects both paths without parsing vision data', () async {
    final root = await Directory.systemTemp.createTemp('r23-media-');
    addTearDown(() async { await root.delete(recursive: true); });
    final storage = _LegacyStorage(root);
    expect(await storage.pruneUnreferencedFiles(db: db), 0);
    final original = await File('${root.path}/originals/keep.png').create(recursive: true);
    final thumb = await File('${root.path}/thumbnails/keep.png').create(recursive: true);
    final orphan = await File('${root.path}/originals/orphan.png').create();
    await sql.rawInsert("INSERT INTO messages(id,role,content,created_at) VALUES ('m','user','image',1)");
    // A damaged legacy metadata field must not affect path-only cleanup.
    await sql.rawInsert("""
      INSERT INTO message_attachments(id,message_id,kind,original_path,thumbnail_path,
        mime_type,byte_size,width,height,source,created_at,vision_summary)
      VALUES ('image','m','image','originals/keep.png','thumbnails/keep.png',
              'image/png',1,1,1,'user',1,zeroblob(128))
    """);
    expect(await storage.pruneUnreferencedFiles(db: db), 1);
    expect(await original.exists(), isTrue);
    expect(await thumb.exists(), isTrue);
    expect(await orphan.exists(), isFalse);
    await orphan.create();
    await sql.update('message_attachments', {'thumbnail_path': '../unsafe'});
    await expectLater(storage.pruneUnreferencedFiles(db: db), throwsFormatException);
    expect(await orphan.exists(), isTrue);
  });
}
