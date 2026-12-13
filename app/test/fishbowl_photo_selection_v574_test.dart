import 'package:ai_companion_localfirst/core/fishbowl/island_photo_library.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const white = 'al_00000000000000a1';
  const whale = 'al_00000000000000a2';
  const whaleOld = 'al_00000000000000a3';
  const painting = 'al_00000000000000a4';
  final items = [
    {'item_id': painting, 'kind': 'paint', 'what': '阿鲸的定制画'},
    {
      'item_id': white,
      'kind': 'photo',
      'what': '普通照（合影）',
      'with': [
        {'name': '阿白'},
      ],
    },
    {
      'item_id': whale,
      'kind': 'photo',
      'what': '艺术照（合影）',
      'with': [
        {'name': '阿鲸'},
      ],
    },
    {
      'item_id': whaleOld,
      'kind': 'photo',
      'what': '合照',
      'with': [
        {'name': '阿鲸'},
        {'name': '小黑'},
      ],
    },
  ];
  String? pick(String query, [String user = '']) =>
      IslandPhotoLibrary.selectExisting(
            items,
            query,
            ownerRequest: user,
          )?['item_id']
          as String?;

  test('requested participant is mandatory even if the agent drops it', () {
    expect(pick('阿鲸的合照'), whale);
    expect(pick('和阿鲸的合影'), whale);
    expect(pick('合照', '把你和阿鲸在鱼缸岛拍的合照发给我'), whale);
    expect(pick('最新', '鱼缸岛发给我阿鲸的合照'), whale);
    expect(pick('最新', '鱼缸岛相册里跟阿鲸一起拍的合影给我看'), whale);
    expect(pick('合影', '把鱼缸岛阿鲸的合影发过来'), whale);
    expect(pick('阿白', '鱼缸岛发给我阿鲸的合照'), isNull);
    expect(pick('合照', '鱼缸岛发给我阿鲸和小黑的合照'), whaleOld);
    expect(pick('合照', '鱼缸岛发给我阿鲸和阿白的合照'), isNull);
    expect(pick('合照', '鱼缸岛发给我阿蓝的合照'), isNull);
    expect(pick('合照', '鱼缸岛发给我阿的合照'), isNull);
  });

  test('structured participants take priority over a name in the title', () {
    final shots = [
      {
        'kind': 'photo',
        'what': '阿鲸家的合照',
        'with': [
          {'name': '阿鲸鱼'},
        ],
      },
      {
        'kind': 'photo',
        'what': '合照',
        'with': [
          {'name': '张三'},
        ],
      },
      ...items,
    ];
    expect(
      IslandPhotoLibrary.selectExisting(
        shots,
        '合照',
        ownerRequest: '把和阿鲸的合照发我',
      )?['item_id'],
      whale,
    );
    expect(
      IslandPhotoLibrary.selectExisting(shots, '合照', ownerRequest: '把和张三的合照发我'),
      shots[1],
    );
    expect(IslandPhotoLibrary.selectExisting(shots, '阿鲸鱼的合照'), shots[0]);
  });

  test('ordinal is relative to the owner and agent filters', () {
    expect(pick('第二张'), whale);
    expect(pick('第2张合影', '把鱼缸岛阿鲸的合影发给我'), whaleOld);
    expect(pick('最新', '鱼缸岛发我和阿鲸的第二张合影'), whaleOld);
    expect(pick('第三张', '发给我第二张合照'), isNull);
    expect(pick('第0张'), isNull);
    expect(pick('第100张'), isNull);
    expect(pick('第四张照片'), isNull);
    expect(pick('阿鲸的第二张定制画'), isNull);
  });

  test(
    'exact IDs are preserved, never substitute for a conflicting request',
    () {
      expect(pick(whale), whale);
      expect(pick(painting), painting);
      expect(pick('最新', '鱼缸岛把 $whale 发给我'), whale);
      expect(pick('al_00000000000000ff'), isNull);
      expect(pick(whale + '1'), isNull);
      expect(pick(whale, '发给我 $white'), isNull);
      expect(pick(white, '鱼缸岛发给我阿鲸的合照'), isNull);
      expect(pick(whale, '分享鱼缸岛和阿鲸的第二张合照'), isNull);
    },
  );

  test(
    'photos, requested prints, paintings and generic images stay distinct',
    () {
      expect(pick('最新'), white);
      expect(pick('最新的定制绘画'), painting);
      expect(pick('最新', '鱼缸岛把阿鲸的画发给我'), painting);
      expect(pick('最新', '发给我一张鱼缸岛艺术照'), whale);
      expect(pick('最新', '发给我一张鱼缸岛独照'), isNull);
      expect(pick('图片'), painting);
      expect(pick('定制画', '发给我一张鱼缸岛照片'), isNull);
      expect(pick('照片', '分享鱼缸岛的定制画'), isNull);
      expect(pick('不存在的关键词'), isNull);
    },
  );
}
