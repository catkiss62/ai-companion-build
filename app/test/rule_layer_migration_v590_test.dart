import 'dart:convert';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/rules/rule_layer_content_v0353.dart';
import 'package:ai_companion_localfirst/core/rules/rule_layer_content_v04125.dart';
import 'package:ai_companion_localfirst/core/rules/rule_layer_defaults.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late Database sql;
  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    sql = await db.database;
  });

  Future<int> changes() async =>
      (await sql.rawQuery('SELECT total_changes()')).single.values.first as int;
  String bundled(String key) =>
      defaultRuleLayers.singleWhere((rule) => rule.key == key).content;
  Future<String> stored(String key) async =>
      (await sql.query(
            'rule_layers',
            where: 'key = ?',
            whereArgs: [key],
          )).single['content']
          as String;
  Future<Map<String, dynamic>> archive() async => Map<String, dynamic>.from(
    jsonDecode(jsonEncode(await db.exportAll())) as Map,
  );

  test(
    'steady reads never write rule titles, timestamps or custom edits',
    () async {
      const key = 'immersive_07_nsfw_source';
      await db.updateRuleLayer(key, content: 'my saved rule');
      await sql.update(
        'rule_layers',
        {'title': 'old label'},
        where: 'key = ?',
        whereArgs: [key],
      );
      final first = (await db.listRuleLayers()).singleWhere(
        (rule) => rule.key == key,
      );
      expect(first.title, 'Immersive Intimacy Reference');
      expect(first.content, 'my saved rule');
      final before = await changes();
      for (var i = 0; i < 2; i++) {
        final next = (await db.listRuleLayers()).singleWhere(
          (rule) => rule.key == key,
        );
        expect(next.updatedAt, first.updatedAt);
        expect(next.content, first.content);
      }
      expect(await changes(), before);
    },
  );

  test(
    'known digests match their own key only and preserve even one changed byte',
    () async {
      const key = '06_intimacy_reference';
      const old = ruleContentV0353_06_intimacy_reference;
      expect(bundled(key), isNot(old));
      await db.updateRuleLayer(key, content: old);
      await db.updateRuleLayer('03_appearance_identity', content: old);
      final rules = await db.listRuleLayers();
      expect(rules.singleWhere((r) => r.key == key).content, bundled(key));
      expect(await stored('03_appearance_identity'), old);
      await db.updateRuleLayer(key, content: '$old ');
      final before = await changes();
      await db.listRuleLayers();
      expect(await stored(key), '$old ');
      expect(await changes(), before);
    },
  );

  test(
    'a second edit while reconciling old defaults wins over stale matches',
    () async {
      // The first write triggers the second edit after both old bodies have
      // been read. Updating the later row by key alone loses this edit.
      const earlier = '03_appearance_identity';
      const later = '07_special_doll';
      await db.updateRuleLayer(
        earlier,
        content: ruleContentV04125_03_appearance,
      );
      await db.updateRuleLayer(
        later,
        content: ruleContentV0353_07_special_doll,
      );
      await sql.execute("""
      CREATE TRIGGER save_during_repair AFTER UPDATE OF content ON rule_layers
      WHEN NEW.key = '$earlier'
      BEGIN
        UPDATE rule_layers SET content = 'saved mid-read' WHERE key = '$later';
      END
    """);
      final rules = await db.listRuleLayers();
      expect(await stored(earlier), whaleAppearanceRule);
      expect(
        rules.singleWhere((r) => r.key == later).content,
        'saved mid-read',
      );
      expect(await stored(later), 'saved mid-read');
    },
  );

  test(
    'retire only untouched templates and fill absent defaults once',
    () async {
      for (final entry in {
        '07_special_hunter': ruleContentV0353_07_special_hunter,
        '07_special_double': 'my saved style',
      }.entries) {
        await sql.insert('rule_layers', {
          'key': entry.key,
          'title': 'old',
          'content': entry.value,
          'load_policy': 'template',
          'updated_at': 123,
        });
      }
      await sql.delete(
        'rule_layers',
        where: 'key = ?',
        whereArgs: ['07_special_doll'],
      );
      final rows = await db.listRuleLayers();
      expect(rows.any((r) => r.key == '07_special_hunter'), isFalse);
      expect(await stored('07_special_double'), 'my saved style');
      expect(await stored('07_special_doll'), bundled('07_special_doll'));
      final before = await changes();
      await db.listRuleLayers();
      expect(await changes(), before);
    },
  );

  test(
    'restore with missing old architecture marker keeps custom and disabled layers',
    () async {
      const marker = 'minimal_rule_architecture_v04125_applied';
      await sql.delete('settings', where: 'key = ?', whereArgs: [marker]);
      await db.updateRuleLayer(
        '03_appearance_identity',
        content: 'my custom appearance',
      );
      await db.updateRuleLayer(
        '03_personality_seed',
        content: 'my custom interests',
        enabled: false,
      );
      await db.updateRuleLayer('01_core', content: 'my custom core');
      final original = await archive();
      for (var i = 0; i < 2; i++) {
        await db.importAll(i == 0 ? original : await archive());
        expect(await db.getSetting(marker), '1');
        expect(await stored('03_appearance_identity'), 'my custom appearance');
        expect(await stored('01_core'), 'my custom core');
        final persona = (await db.listRuleLayers()).singleWhere(
          (r) => r.key == '03_personality_seed',
        );
        expect(persona.content, 'my custom interests');
        expect(persona.enabled, isFalse);
      }
    },
  );
}
