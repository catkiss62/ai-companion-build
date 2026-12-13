import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'fishbowl_dsh_chat_test.dart' show IslandFixture;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late IslandFixture f;
  setUp(() async {
    f = IslandFixture();
    await f.open();
  });
  Future<String> sprite(
    IslandSpriteIntent intent, {
    String before = '',
    String epoch = 'same',
  }) => f.service.spriteChat(
    'n',
    intent,
    messageAt: f.now,
    messageId: intent.name,
    previousAssistant: before,
    restoreEpoch: epoch,
    cancelled: () async => false,
  );

  test('only whole-order upper bounds qualify for the exact offer', () async {
    expect(IslandSprites.quotedCents({'text': '整套立绘：最多 0.78001 元'}), 79);
    expect(
      IslandSprites.quotedCents({
        'quote': {'do': 'sprite_set', 'max_total_yuan': 0.82},
      }),
      82,
    );
    for (final guide in [
      '单张立绘 0.78 元',
      '整套地图立绘：0.78 元起',
      '整套立绘：最多 1 元\n整套立绘：最多 2 元',
    ]) {
      expect(IslandSprites.quotedCents({'text': guide}), isNull);
    }
    expect(IslandSprites.intent('用生图画张鱼缸岛立绘发给我'), isNull);
    expect(await sprite(IslandSpriteIntent.confirm), contains('先对我说'));
    expect(f.host.sent, isEmpty);
  });

  test(
    'restore, price change and expiration invalidate a displayed quote',
    () async {
      final offer = await sprite(IslandSpriteIntent.offer);
      expect(offer, contains('0.78'));
      expect(
        await sprite(
          IslandSpriteIntent.confirm,
          before: offer,
          epoch: 'restored',
        ),
        contains('不符'),
      );
      f.host.guide = '整套地图立绘：固定总价 0.88 元';
      expect(
        await sprite(IslandSpriteIntent.confirm, before: offer),
        contains('报价变了'),
      );
      f.now = f.now.add(const Duration(minutes: 11));
      expect(
        await sprite(IslandSpriteIntent.confirm, before: offer),
        contains('过期'),
      );
      expect(f.host.sent, isEmpty);
    },
  );

  test(
    'concurrent confirmations authorize one official sprite invocation and carry the quoted cents',
    () async {
      final offer = await sprite(IslandSpriteIntent.offer);
      expect(IslandSprites.shownRef(offer), isNotNull);
      final answers = await Future.wait([
        for (var i = 0; i < 2; i++)
          sprite(IslandSpriteIntent.confirm, before: offer),
      ]);
      expect(f.host.invoked, hasLength(1), reason: answers.toString());
      final call = f.host.invoked.single;
      expect(call['name'], 'fishbowl_isle_act');
      expect(call['context']['ownerApproval'], true);
      expect(call['context']['quoteCents'], 78);
      expect(call['args']['world'], {'do': 'sprite_set', 'tall': 1.58});
      expect(call['args']['owner_words'], IslandSprites.confirmWords);
      expect(f.host.sent, hasLength(1), reason: answers.toString());
      expect(
        await sprite(IslandSpriteIntent.confirm, before: offer),
        contains('已经受理'),
      );
      expect(f.host.sent, hasLength(1));
    },
  );
}
