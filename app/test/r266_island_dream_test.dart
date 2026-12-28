import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/memory/memory_retrieval_policy.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/memory_item.dart';
import 'package:ai_companion_localfirst/core/self/dream_material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  test('R26.6 dream background preserves chat provenance without reviving an island log or withdrawn photo', () async {
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    final sql = await db.database;
    final now = DateTime(2026, 12, 25, 9);
    const query = '还记得我们一起看的冬夜灯船和你的朋友雾铃吗？';
    const friend = '雾铃是我在鱼缸岛认识的朋友。';
    const shared = '我和用户一起看了冬夜灯船，选了一盏留作纪念。';
    await db.insertMessage(ChatMessage(
      id: 'u', role: 'user', content: query, createdAt: now.subtract(const Duration(minutes: 2)),
    ));
    await db.insertMessage(ChatMessage(
      id: 'a', role: 'assistant', content: '记得呀。', createdAt: now.subtract(const Duration(minutes: 1)),
    ));
    for (final (id, text) in [
      ('friend', friend),
      ('shared', shared),
      ('log', '冬夜灯船活动中雾铃获得一个印章。'),
      ('withdrawn', '和雾铃在冬夜灯船前合照。'),
    ]) {
      await sql.insert('memory_items', {
        'id': id, 'kind': 'shared_experience', 'content': text,
        'tags': id == 'shared' ? '共同纪念' : '鱼缸岛|雾铃',
        'source': id == 'log' ? 'fishbowl:sample:event' : 'conversation_turn:old',
        'source_valid': id == 'withdrawn' ? 0 : 1,
        'created_at': now.millisecondsSinceEpoch, 'updated_at': now.millisecondsSinceEpoch,
      });
    }

    final saved = await sql.query('memory_items', where: 'id = ?', whereArgs: ['shared']);
    expect(MemoryRetrievalPolicy.evaluate(
      item: MemoryItem.fromDb(saved.single), query: '还记得冬夜灯船吗？', now: now,
    ).direct, isTrue);
    for (final weekly in [false, true]) {
      final material = await DreamMaterial.collect(db, {}, now, weekly: weekly);
      final prior = material.background.where((r) => r['kind'] == 'prior_memory_interpretation');
      expect(prior.map((r) => r['text']), unorderedEquals([shared, friend]));
      expect(prior.map((r) => r['evidence_allowed']), everyElement(isFalse));
      expect(material.sources.map((s) => s.id), unorderedEquals(['chat:u', 'chat:a']));
    }
  });
}
