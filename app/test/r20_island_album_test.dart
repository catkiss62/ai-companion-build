import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_photo_library.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final now = DateTime.utc(2026, 12, 26, 4);
  Map shot(DateTime at) => {
    'kind': 'photo', 'what': '普通照', 'place': '东街',
    'ts': at.millisecondsSinceEpoch ~/ 1000,
  };
  final eve = shot(DateTime.utc(2026, 12, 24, 15, 59));
  final midnight = shot(DateTime.utc(2026, 12, 24, 16));
  final afternoon = shot(DateTime.utc(2026, 12, 25, 6));
  final items = [midnight, eve, afternoon];
  Map? choose(String owner, [String plan = '']) =>
      IslandPhotoLibrary.selectForVision(items, plan, owner, reference: now);

  test('Beijing dates survive a spoken pause and the planner cannot change the day', () {
    expect(choose('12月24号，看看鱼缸岛的照片里有什么'), same(eve));
    expect(choose('看看岛上的照片，就是2026年12月24日晚上拍的那张'), same(eve));
    expect(choose('12月25日上午的照片'), same(midnight));
    expect(choose('12月25日下午的照片'), same(afternoon));
    expect(choose('2026-12-24的照片', '12/25的照片'), isNull);
    expect(choose('2026/12/24的照片', '12月24日'), same(eve));
    expect(choose('12.24在西街拍的照片'), isNull);
    expect(choose('2026年2月30日的照片'), isNull);
    expect(choose('12月24日的第二张照片'), isNull);
    expect(choose('12月25日的第二张照片'), same(midnight));
    expect(() => choose('12月25日的照片'), throwsA(isA<IslandError>()));
    expect(IslandPhotoLibrary.chatPointer('刚才你发的12月24日那张照片', send: false), isFalse);
  });

  test('year matters and an undated photo cannot satisfy a calendar request', () {
    final old = shot(DateTime.utc(2025, 12, 24, 12));
    Map? pick(String text) => IslandPhotoLibrary.selectExisting([old, eve], text);
    expect(pick('2025年12月24号的照片'), same(old));
    expect(pick('2026-12-24的照片'), same(eve));
    expect(() => pick('12月24日的照片'), throwsA(isA<IslandError>()));
    expect(() => IslandPhotoLibrary.selectExisting([
      {'kind': 'photo'},
    ], '12月24日的照片'), throwsA(isA<IslandError>()));
  });

  test('Chinese ordinals use the filtered order, never the month or day numbers', () {
    final shots = List.generate(99, (i) => shot(
      DateTime.utc(2026, 12, 24, 13).subtract(Duration(minutes: i)),
    ));
    Map? pick(String text, [String plan = '']) => IslandPhotoLibrary.selectExisting(
      [midnight, ...shots.reversed], plan, ownerRequest: '12月24日的$text照片',
    );
    expect(pick('第十张'), same(shots[9]));
    expect(pick('第十一张', '第11张'), same(shots[10]));
    expect(pick('第二十张'), same(shots[19]));
    expect(pick('第二十四张'), same(shots[23]));
    expect(pick('第九十九张'), same(shots.last));
    expect(pick('倒数第十一张'), same(shots[88]));
    expect(pick('第十一张', '第二十一张'), isNull);
    expect(pick('第十十张'), isNull);
    expect(pick('第零张'), isNull);
    expect(pick('第100张'), isNull);
  });
}
