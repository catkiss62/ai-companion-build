import 'package:ai_companion_localfirst/core/memory/island_memory_origin.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/memory_item.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final at = DateTime(2026, 12, 24);
  const reply = '青檀送你的贝壳好漂亮';
  const gift = '朋友青檀送了我贝壳。';
  const proposal = {'kind': 'shared_experience', 'content': gift};

  test('R26.6 a bound story without a place name can supply a hint, never a new relationship', () {
    final share = ChatMessage(id: 'fishbowl:sample:1', role: 'assistant',
        content: '青檀送了我贝壳。', isProactive: true, createdAt: at);
    IslandMemoryOrigin origin(bool admitted, String text) => IslandMemoryOrigin.forTurn(
      user: text, assistant: '对呀', candidates: const [], outbound: share,
      verifiedStory: admitted,
    );
    final active = origin(true, reply);
    expect(active.hint, contains('主动分享来自鱼缸岛'));
    expect(active.hint, isNot(contains(share.id)));
    expect(active.confirmed([proposal]), isEmpty);
    expect(origin(false, reply).hint, isEmpty);
    expect(origin(true, '青檀画画了吗').hint, isEmpty);
  });

  test('R26.6 only a related valid memory offers context and cannot dictate a label', () {
    IslandMemoryOrigin prior(String text, {bool valid = true, String tag = '鱼缸岛'}) =>
        IslandMemoryOrigin.forTurn(user: text, assistant: '是呀', candidates: [
          MemoryItem(id: 'past', kind: 'shared_experience', content: gift, tags: [tag],
              importance: .8, sourceValid: valid, createdAt: at, updatedAt: at),
        ]);
    expect(prior(reply).hint, contains('鱼缸岛'));
    expect(prior(reply).confirmed([proposal]), isEmpty);
    expect(prior(reply, valid: false).hint, isEmpty);
    expect(prior(reply, tag: '鱼缸').hint, isEmpty);
    expect(prior('青檀在群里发了画').hint, isEmpty);
  });

  test('R26.6 only a literal island friend statement can restore omitted wording', () {
    IslandMemoryOrigin from(String text) =>
        IslandMemoryOrigin.forTurn(user: text, assistant: '', candidates: const []);
    final origin = from('我在鱼缸岛认识的朋友青檀送了我贝壳！');
    expect(origin.confirmed([null, {'kind': 'preference', 'content': gift}, proposal]), [1]);
    expect(origin.confirmed([{...proposal, 'action': 'correct'}]), isEmpty);
    expect(from('我没说过在鱼缸岛认识的朋友青檀送了我贝壳。').confirmed([proposal]), isEmpty);
    expect(from('我去鱼缸岛玩过。朋友青檀送了我贝壳。').confirmed([proposal]), isEmpty);
  });

  test('R26.6 normalize only independent tags including aliases within the existing limit', () {
    expect(IslandMemoryOrigin.canonicalTags(['鱼缸', '鱼缸日记', '鱼缸岛', '贝壳']),
        ['鱼缸岛', '鱼缸日记', '贝壳']);
    final full = List.generate(12, (i) => '标签$i');
    expect(IslandMemoryOrigin.canonicalTags(full), ['鱼缸岛', ...full.take(11)]);
  });
}
