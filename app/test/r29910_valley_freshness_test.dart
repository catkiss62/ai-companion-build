import 'dart:io';

import 'package:ai_companion_localfirst/core/valley/valley_fishing.dart';
import 'package:ai_companion_localfirst/core/valley/valley_sharing.dart';
import 'package:flutter_test/flutter_test.dart';

import 'valley_fishing_test.dart' show Device, factRow, original;

const _harvest = '第2天 07:00 本人收获动作结算记录「摘了草莓」';
const _water = '第2天 07:05 本人浇水动作结算记录「给菜地浇水」';
const _day = Duration(hours:24);

void main() {
  late Device d;
  late Directory directory;
  late ValleySharing sharing;
  late int old;
  late int saved;
  late DateTime now;
  late List<String> lines;
  List<int>? times;

  setUp(() async {
    now = DateTime.now();
    saved = now.millisecondsSinceEpoch - 1000;
    old = saved - const Duration(hours:49).inMilliseconds;
    directory = await Directory.systemTemp.createTemp('valley-timed-');
    d = Device();
    lines = [];
    times = [];
    d.row = {...original, 'savedAt': old - 60000, 'eventSavedAt': old - 120000};
    d.factOverride = (topic) async => {
      ...factRow(topic, lines:lines),
      'time':d.row['time'], 'savedAt':d.row['savedAt'], 'revision':d.row['revision'],
      if (times != null) 'resultTimes':times,
    };
    await d.bind();
    sharing = ValleySharing.inject(d.link, () async => directory);
    expect(await sharing.enable(includeResults:true, current:() async => true),
        ValleyShareMode.results);
    d.row = {...d.row, 'time':1870, 'savedAt':saved,
        'revision':'d1234567-1234-1234-1234-123456789abc'};
    lines = [_harvest];
    times = [old];
  });
  tearDown(() async { await directory.delete(recursive:true); });

  test('a resave 49 hours later keeps history readable without reviving candidates', () async {
    expect(await sharing.offer(now), isNull);
    final history = await d.link.inspectFacts('results', currentTurn:() async => true);
    expect(history.facts, [_harvest]);
    expect(history.resultTimes, [old]);
    times = [0];
    expect(await sharing.offer(now), isNull);
    times = null;
    expect(await sharing.offer(now), isNull);
    expect((await d.link.inspectFacts('results', currentTurn:() async => true)).facts, [_harvest]);
  });

  test('mixed dates offer only the fresh line and revalidate before committing', () async {
    lines = [_harvest, _water];
    times = [old, saved - 100];
    final offer = (await sharing.offer(now))!;
    expect(offer.details, [_water]);
    expect(offer.prompt, isNot(contains('草莓')));
    expect(await sharing.current(offer, now:now), isTrue);
    expect(await sharing.stageDelivery(offer), isTrue);
    times = [old, saved - 200];
    expect(await sharing.current(offer, now:now), isFalse);
    expect(await sharing.stageDelivery(offer), isFalse);
  });

  test('overnight deferral respects the settlement deadline even with a newer save', () async {
    final event = now.subtract(const Duration(hours:12));
    times = [event.millisecondsSinceEpoch];
    final deadline = event.add(_day);
    final before = deadline.subtract(const Duration(milliseconds:1));
    final offer = (await sharing.offer(now))!;
    expect(await sharing.current(offer, now:before), isTrue);
    expect(await sharing.offer(deadline), isNull);
    expect(await sharing.current(offer, now:deadline), isFalse);
  });

  test('time evidence has to belong to the returned result lines and this save', () {
    for (final invalid in <Object?>[null, [], [1, 2], [-1], [saved + 1], [1.0], 'time']) {
      expect(() => ValleyFactsSnapshot.parse({
        ...factRow('results', lines:lines), 'savedAt':saved, 'resultTimes':invalid,
      }, 'results'), throwsA(isA<FishingFailure>()));
    }
    expect(() => ValleyFactsSnapshot.parse({
      ...factRow('chat'), 'resultTimes':[0],
    }, 'chat'), throwsA(isA<FishingFailure>()));
  });
}
