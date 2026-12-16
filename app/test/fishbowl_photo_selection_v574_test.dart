import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_photo_library.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('spoken questions, Beijing day, actual chronology and reverse index', () {
    final now = DateTime.utc(2026, 12, 16, 2);
    Map shot(int hour, String name) => {
      'kind': 'photo', 'what': '普通照（合影）', 'with': [name],
      'ts': DateTime.utc(2026, 12, 15, hour).millisecondsSinceEpoch ~/ 1000,
      'place': '东街',
    };
    final day = shot(9, '阿晴'), night = shot(14, '阿晴'), next = shot(16, '小蓝');
    final all = [day, next, night];
    Map? choose(String text) =>
        IslandPhotoLibrary.selectForVision(all, '', text, reference: now);
    expect(choose('鱼缸岛，你能看到昨天晚上和阿晴的合影吗？'), same(night));
    expect(choose('你能看到的最新一张照片是什么？'), same(next));
    expect(choose('昨晚东街的照片里有什么'), same(night));
    expect(choose('昨晚和阿晴的合影你觉得好看吗'), same(night));
    expect(choose('今天的照片里有什么'), same(next));
    expect(choose('相册倒数第二张照片'), same(night));
    expect(choose('倒数第一张照片'), same(day));
    expect(choose('倒数第四张照片'), isNull);
    expect(choose('昨天和小蓝的合照'), isNull);
    expect(() => choose('昨天和阿晴的合照'), throwsA(isA<IslandError>()));
    expect(choose('昨天最新一张照片'), same(night));
    expect(choose('昨天在西街的照片'), isNull);
    expect(() => IslandPhotoLibrary.selectForVision([
      {'what': '普通照', 'kind': 'photo'}
    ], '', '昨天的照片', reference: now), throwsA(isA<IslandError>()));
  });
  test(
    'visual questions retain explicit owner conditions and relative order',
    () {
      final shots = [
        {'kind': 'photo', 'item_id': 'al_0000000000000001', 'what': '花园'},
        {'kind': 'photo', 'item_id': 'al_0000000000000002', 'what': '港口'},
        {
          'kind': 'photo',
          'item_id': 'al_0000000000000003',
          'what': '合照',
          'with': ['阿晴'],
        },
      ];
      Map? select(String text, [String query = '照片']) =>
          IslandPhotoLibrary.selectForVision(shots, query, text);
      expect(select('鱼缸岛你看看第二张照片里有什么', ''), shots[1]);
      expect(select('鱼缸岛相册里第二张照片是什么样？', ''), shots[1]);
      expect(select('你刚才发的花园那张照片里有什么'), shots.first);
      expect(select('你能看一下鱼缸岛里第二张照片吗？', ''), shots[1]);
      expect(select('你看看鱼缸岛里港口那张照片', ''), shots[1]);
      expect(select('鱼缸岛里最新的照片里有什么', ''), shots[0]);
      expect(select('你看看鱼缸岛里和阿晴的合照怎么样', ''), shots[2]);
      expect(select('鱼缸岛第二张照片里面穿的衣服是什么颜色？', ''), shots[1]);
      expect(select('鱼缸岛相册里和阿晴的合照好看吗'), shots[2]);
      expect(select('你去看看鱼缸岛港口那张照片，图里是什么'), shots[1]);
      expect(select('你看看鱼缸岛相册里最新的照片'), shots.first);
      expect(select('鱼缸岛 al_0000000000000001 里有什么'), shots.first);
      expect(select('鱼缸岛第二张照片里有什么', '第一张照片'), isNull);
      expect(select('看看鱼缸岛港口的照片，里面有什么', '花园的照片'), isNull);
      expect(select('鱼缸岛相册里和阿晶的合照好看吗'), isNull);
      expect(select('鱼缸岛 al_0000000000000004 里有什么'), isNull);
      expect(() => select('看看鱼缸岛相册里的照片'), throwsA(isA<IslandError>()));
      shots.add({...shots.first, 'item_id': 'al_0000000000000004'});
      expect(
        () => select('你刚才发的花园那张照片里有什么', '第一张'),
        throwsA(isA<IslandError>()),
      );
    },
  );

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
