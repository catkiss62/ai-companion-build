import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/natural_chat_migration.dart';
import 'package:ai_companion_localfirst/core/database/spoken_dialogue_default_migration.dart';
import 'package:ai_companion_localfirst/core/integration/moe_expression_default_policy.dart';
import 'package:ai_companion_localfirst/core/reference/world_book_content_v04156_user.dart';
import 'package:ai_companion_localfirst/core/reference/world_book_natural_chat_v042134.dart';
import 'package:ai_companion_localfirst/core/rules/rule_layer_content_v04125.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const natural = 'default.worldbook.natural_chat';
  const minimal = 'minimal_persona_default_v04125_applied';
  const runtime = 'worldbook_runtime_v04126_applied';
  late AppDatabase db;
  late Database sql;

  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    sql = await db.database;
  });
  Future<void> forget(String key) =>
      sql.delete('settings', where: 'key=?', whereArgs: [key]);
  Future<Map<String, Object?>> row(String id) async => (await sql.query(
    'reference_documents',
    where: 'id=?',
    whereArgs: [id],
  )).single;
  Future<void> rule(String key, String content) async {
    await sql.insert('rule_layers', {
      'key': key,
      'title': key,
      'load_policy': 'daily',
      'content': content,
      'updated_at': 1,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<String> value(String key) async =>
      (await sql.query(
            'rule_layers',
            where: 'key=?',
            whereArgs: [key],
          )).single['content']
          as String;

  test(
    'one launch installs only the approved current natural-chat body',
    () async {
      await sql.execute(
        '''CREATE TRIGGER no_rewrites BEFORE UPDATE OF raw_content ON reference_documents
      WHEN OLD.id = '$natural' BEGIN SELECT RAISE(ABORT, 'intermediate revision'); END''',
      );
      await db.ensureReady();
      expect((await row(natural))['raw_content'], worldBookNaturalChatV042134);
      for (final key in [
        naturalChatV115Marker,
        naturalChatV116Marker,
        naturalChatV134Marker,
        spokenDialogueDefaultMarkerV042108,
        spokenDialogueDefaultMarkerV042120,
        minimal,
        runtime,
      ]) {
        expect(await db.getSetting(key), '1');
      }
      final before = await row(natural);
      await db.ensureReady();
      expect(await row(natural), before);
      expect(await db.getSetting('moe_expression_enabled'), '1');
    },
  );

  test(
    'partial historical flags do not authorize a reset or resurrect deleted content',
    () async {
      await db.ensureReady();
      await rule('02_daily', 'custom daily');
      await rule('03_behavior', 'custom behavior');
      await db.setSetting('personality_base_key', 'playful');
      await db.setSetting('personality_posture_key', 'younger');
      await db.setSetting('moe_expression_enabled', '0');
      await sql.update(
        'reference_documents',
        {'raw_content': 'edited', 'enabled': 0},
        where: 'id=?',
        whereArgs: [natural],
      );
      for (final key in [
        minimal,
        runtime,
        MoeExpressionDefaultPolicy.markerKey,
        naturalChatV115Marker,
        naturalChatV116Marker,
        spokenDialogueDefaultMarkerV042108,
      ]) {
        await forget(key);
      }
      await db.ensureReady();
      expect(await db.getSetting('personality_base_key'), 'playful');
      expect(await db.getSetting('personality_posture_key'), 'younger');
      expect(await db.getSetting('moe_expression_enabled'), '0');
      expect(await value('02_daily'), 'custom daily');
      expect(await value('03_behavior'), 'custom behavior');
      expect((await row(natural))['raw_content'], 'edited');
      expect((await row(natural))['enabled'], 0);
      await sql.delete(
        'reference_documents',
        where: 'id=?',
        whereArgs: [natural],
      );
      await forget(naturalChatV115Marker);
      await db.ensureReady();
      expect(
        await sql.query('reference_documents', where: "name='对话活人感'"),
        isEmpty,
      );
    },
  );

  test(
    'alternating backups read revision markers from the restored database',
    () async {
      await db.ensureReady();
      await sql.update(
        'reference_documents',
        {'raw_content': 'manual after refresh', 'enabled': 0, 'priority': 73},
        where: 'id=?',
        whereArgs: [natural],
      );
      await db.setSetting('personality_base_key', 'playful');
      await db.setSetting('moe_expression_enabled', '0');
      for (final key in [
        runtime,
        MoeExpressionDefaultPolicy.markerKey,
        naturalChatV115Marker,
        naturalChatV116Marker,
      ]) {
        await forget(key);
      }
      final edited = jsonEncode(await db.exportAll());
      await forget(naturalChatV134Marker);
      await db.setSetting(naturalChatV116Marker, '1');
      final beforeRefresh = jsonEncode(await db.exportAll());
      for (final archive in [edited, beforeRefresh, edited]) {
        await db.importAll(jsonDecode(archive) as Map<String, dynamic>);
        await db.ensureReady();
        final entry = await row(natural);
        expect(
          entry['raw_content'],
          archive == edited
              ? 'manual after refresh'
              : worldBookNaturalChatV042134,
        );
        expect(entry['enabled'], 0);
        expect(entry['priority'], 73);
        expect(await db.getSetting('personality_base_key'), 'playful');
        expect(await db.getSetting('moe_expression_enabled'), '0');
        expect(await db.getSetting(runtime), '1');
        expect(await db.getSetting(naturalChatV116Marker), '1');
        expect(await db.getSetting(naturalChatV134Marker), '1');
      }
    },
  );

  test(
    'a newer spoken revision protects an old template deliberately pasted back',
    () async {
      await db.ensureReady();
      const id = 'builtin.worldbook.natural_dialogue';
      await sql.update(
        'reference_documents',
        {'raw_content': worldBookNaturalDialogueV04157, 'enabled': 0},
        where: 'id=?',
        whereArgs: [id],
      );
      final edited = await row(id);
      await forget(spokenDialogueDefaultMarkerV042108);
      await db.ensureReady();
      expect(await db.getSetting(spokenDialogueDefaultMarkerV042108), '1');
      expect(await row(id), edited);
    },
  );

  test(
    'a real pre-worldbook install keeps hand edits while clearing exact templates',
    () async {
      await rule('02_daily', ruleContentV04125_02_daily);
      await rule(
        '09_action_expression_experiment',
        '${ruleContentV04125_09_action} custom',
      );
      await rule('03_personality_seed', 'user choice');
      await db.ensureReady();
      expect(await value('02_daily'), '');
      expect(
        await value('09_action_expression_experiment'),
        '${ruleContentV04125_09_action} custom',
      );
      expect(await value('03_personality_seed'), 'user choice');
      expect(await db.getSetting(runtime), '1');
    },
  );

  test(
    'the latest natural-chat upgrade remains one-shot on a pre-refresh backup',
    () async {
      await migrateNaturalChatV042116(sql);
      await sql.update(
        'reference_documents',
        {'raw_content': 'old draft', 'enabled': 0},
        where: 'id=?',
        whereArgs: [natural],
      );
      await db.ensureReady();
      expect((await row(natural))['raw_content'], worldBookNaturalChatV042134);
      expect((await row(natural))['enabled'], 0);
      await sql.update(
        'reference_documents',
        {'raw_content': 'new draft'},
        where: 'id=?',
        whereArgs: [natural],
      );
      await db.ensureReady();
      expect((await row(natural))['raw_content'], 'new draft');
    },
  );

  test(
    'failed marker insert rolls back every related reset before retry',
    () async {
      await rule('02_daily', ruleContentV04125_02_daily);
      await sql.execute(
        '''CREATE TRIGGER broken_marker BEFORE INSERT ON settings
      WHEN NEW.key = '$runtime' BEGIN SELECT RAISE(ABORT, 'mock interruption'); END''',
      );
      await expectLater(db.ensureReady(), throwsException);
      expect(await db.getSetting(minimal), isNull);
      expect(await db.getSetting(runtime), isNull);
      expect(await value('02_daily'), ruleContentV04125_02_daily);
      await sql.execute('DROP TRIGGER broken_marker');
      await db.ensureReady();
      expect(await value('02_daily'), '');
      expect(await db.getSetting(runtime), '1');
    },
  );
}
