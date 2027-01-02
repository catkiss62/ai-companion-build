import 'dart:io';

import 'package:ai_companion_localfirst/core/valley/valley_fishing.dart';
import 'package:ai_companion_localfirst/core/valley/valley_sharing.dart';
import 'package:ai_companion_localfirst/features/valley/valley_link_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'valley_fishing_test.dart' show Device, factRow, original;

const _next = 'd1234567-1234-1234-1234-123456789abc';
const _later = 'e1234567-1234-1234-1234-123456789abc';
const _line = '第2天 07:00 本人收获动作结算记录「摘了草莓」';
final _stamp = (original['savedAt']! as int) + 60000;
final _now = DateTime.fromMillisecondsSinceEpoch(_stamp + 10000);

FishingRow _advance({bool cast = true}) => {
  ...original, 'revision':_next, 'savedAt':_stamp, 'time':1870,
  if (cast) ...{'seq':2,'eventSavedAt':_stamp,'at':1860},
};

class _ScreenSharing extends ValleySharing {
  _ScreenSharing(Device d) : super.inject(d.link, () async => throw StateError('unexpected I/O'));
  ValleyShareMode selected = ValleyShareMode.off;
  @override
  Future<ValleyShareMode> mode() async => selected;
  @override
  Future<ValleyShareMode> enable({required bool includeResults,
      required Future<bool> Function() current}) async {
    expect(await current(), isTrue);
    return selected = includeResults ? ValleyShareMode.results : ValleyShareMode.fishing;
  }
  @override
  Future<void> disable() async { selected = ValleyShareMode.off; }
}

void main() {
  group('R29.8.2 independent device grant and save evidence', () {
    late Device d;
    late Directory directory;
    late ValleySharing sharing;
    ValleySharing fresh() => ValleySharing.inject(d.link, () async => directory, clock:()=>_now);
    Future<ValleyShareMode> enable({bool results = false}) =>
        sharing.enable(includeResults: results, current: () async => true);

    setUp(() async {
      directory = await Directory.systemTemp.createTemp('valley-share-');
      d = Device();
      await d.bind();
      sharing = fresh();
    });
    tearDown(() async { await directory.delete(recursive:true); });

    test('no background game read by default, v1 never queries v2, no backlog', () async {
      final reads = d.reads;
      expect(await sharing.offer(_now), isNull);
      expect(d.reads, reads);
      expect(await enable(), ValleyShareMode.fishing);
      expect(await sharing.offer(_now), isNull);
      d.row = _advance(cast:false);
      expect(await sharing.offer(_now), isNull);
      d.row = _advance();
      final pending = (await sharing.offer(_now))!;
      expect(pending.messageId, startsWith('valley-share:'));
      expect(pending.prompt, contains('第2天 07:00'));
      expect(pending.cast!.result, contains('鲫鱼'));
      expect(pending.prompt, isNot(contains(original['saveId'])));
      expect(pending.details, isEmpty);
      expect(await fresh().current(pending, now:_now), isTrue);
      d.row = {...d.row, 'revision':_later, 'savedAt':_stamp + 1000};
      expect(await sharing.current(pending, now:_now), isFalse);
      final latest = (await sharing.offer(_now))!;
      expect(latest.messageId, pending.messageId);
      await sharing.consume(latest);
      expect(await fresh().offer(_now), isNull);
      expect(await sharing.localCurrent(latest), isFalse);
      d.row = {...d.row, 'savedAt':_stamp + 2000};
      expect(await sharing.offer(_now), isNull);
      expect(d.factReads, isEmpty);
    });

    test('a new save after interrupted delivery cannot repeat members of the committed batch', () async {
      var lines = <String>['第2天 06:45 本人账本收入2G'];
      d.factOverride = (_) async => {
        ...factRow('results', lines:lines), 'time':d.row['time'],
        'savedAt':d.row['savedAt'], 'revision':d.row['revision'],
      };
      await enable(results:true);
      d.row = _advance();
      lines = [_line];
      final first = (await sharing.offer(_now))!;
      expect(await sharing.stageDelivery(first), isTrue);
      final sent = <String>{};
      ValleySharing restart() => ValleySharing.inject(d.link, () async => directory,
          delivered:(id) async => sent.contains(id));
      // Failure before the transaction commits is still retryable.
      expect((await restart().offer(_now))!.messageId, first.messageId);
      sent.add(first.messageId);
      d.row = {...d.row, 'time':1890, 'revision':_later, 'savedAt':_stamp+1000};
      const next = '第2天 07:20 本人账本收入8G';
      lines = [_line, next];
      final recovered = (await restart().offer(_now))!;
      expect(recovered.cast, isNull);
      expect(recovered.details, [next]);
      await sharing.disable();
      expect(await sharing.stageDelivery(recovered), isFalse);
      expect(await restart().offer(_now), isNull);
    });

    test('a pending share that crosses the freshness limit cannot be sent', () async {
      await enable();
      d.row = _advance();
      final deadline = DateTime.fromMillisecondsSinceEpoch(_stamp).add(const Duration(days:1));
      final before = deadline.subtract(const Duration(milliseconds:1));
      final pending = (await sharing.offer(before))!;
      expect(await sharing.current(pending, now:before), isTrue);
      expect(await sharing.current(pending, now:deadline), isFalse);
    });

    test('v1 fallback once when requested results are unavailable, older saves stay queryable', () async {
      d.factOverride = (_) async => {'version':2, 'status':'disabled'};
      expect(await enable(results:true), ValleyShareMode.fishing);
      d.row = _advance();
      expect((await sharing.offer(_now))!.cast, isNotNull);
      expect(await sharing.offer(_now.add(const Duration(days:1))), isNull);
      expect((await d.link.inspect()).result, contains('鲫鱼'));
      expect(d.factReads, ['results']);
    });

    test('new personal results only, grouped, bounded to one verified save and watermarked on consumption', () async {
      var lines = <String>['第2天 06:45 本人账本收入2G'];
      d.factOverride = (topic) async => {
        ...factRow(topic, lines:lines), 'time':d.row['time'],
        'savedAt':d.row['savedAt'], 'revision':d.row['revision'],
      };
      expect(await enable(results:true), ValleyShareMode.results);
      d.row = _advance(cast:false);
      lines = ['第2天 07:10 公共农田已结算地块节选', '第1天 16:10 本人移动动作结算记录'];
      expect(await sharing.offer(_now), isNull);
      lines.addAll([_line, _line, '第2天 07:05 本人账本收入2G']);
      final batch = (await sharing.offer(_now))!;
      expect(batch.cast, isNull);
      expect(batch.details, [_line, '第2天 07:05 本人账本收入2G']);
      expect(batch.prompt, isNot(contains('公共农田')));
      expect(await sharing.current(batch, now:_now), isTrue);
      await sharing.consume(batch);
      expect(await fresh().offer(_now), isNull);
      d.row = {...d.row,'revision':_later,'savedAt':_stamp+1000,'time':1890};
      lines = ['第2天 07:02 本人播种动作结算记录'];
      expect(await sharing.offer(_now), isNull);
      expect(d.factReads, everyElement('results'));
      for (final file in directory.listSync().whereType<File>()) {
        final content = file.readAsStringSync();
        expect(content, isNot(contains('草莓')));
        expect(content, isNot(contains('test-resident')));
      }
    });

    test('changed resident, rollback, mixed revisions, revoked or stale evidence never verify', () async {
      await enable(results:true);
      d.row = _advance();
      expect(await sharing.offer(_now), isNull);
      d.factOverride = (topic) async => {...factRow(topic, lines:[_line]),
        'revision':_next,'savedAt':_stamp,'time':1870};
      final both = (await sharing.offer(_now))!;
      expect(both.cast, isNotNull);
      expect(both.details, [_line]);
      d.row = {..._advance(),'residentId':'other'};
      expect(await sharing.current(both, now:_now), isFalse);
      d.row = {..._advance(),'branch':_later};
      expect(await sharing.offer(_now), isNull);
      d.row = _advance();
      d.factOverride = (_) async => {'version':2,'status':'stale'};
      expect(await sharing.current(both, now:_now), isFalse);
      d.row = {'version':1,'status':'disabled'};
      expect(await sharing.offer(_now), isNull);
    });

    test('late consume cannot restore a revoked grant or erase a later one', () async {
      await enable();
      d.row = _advance();
      final old = (await sharing.offer(_now))!;
      await sharing.disable();
      expect(await sharing.localCurrent(old), isFalse);
      await sharing.consume(old);
      expect(await fresh().mode(), ValleyShareMode.off);
      await enable();
      await sharing.consume(old);
      expect(await fresh().mode(), ValleyShareMode.fishing);
      expect(await fresh().offer(_now), isNull);
      await d.link.disconnect();
      await d.bind();
      expect(await sharing.mode(), ValleyShareMode.off);
      await enable();
      d.owner = 'after-restore';
      expect(await sharing.mode(), ValleyShareMode.off);
    });

    test('interruption before permission commit leaves no grant', () async {
      await expectLater(sharing.enable(includeResults:false,current:() async => false),
          throwsA(isA<FishingFailure>()));
      expect(await sharing.mode(), ValleyShareMode.off);
    });
  });

  testWidgets('sharing requires separate confirmation and results are opt-in', (tester) async {
    final d = Device();
    await d.bind();
    final sharing = _ScreenSharing(d);
    await tester.pumpWidget(MaterialApp(home: ValleyLinkPage(link:d.link, sharing:sharing)));
    await tester.pumpAndSettle();
    Future<void> tap(String text) async {
      final target = find.text(text);
      await tester.ensureVisible(target);
      await tester.pumpAndSettle();
      await tester.tap(target);
      await tester.pumpAndSettle();
    }
    await tap('设置主动分享');
    await tap('取消');
    expect(sharing.selected, ValleyShareMode.off);
    // Same resident and save, but a new grant generation during the dialog.
    await tap('设置主动分享');
    await d.link.disconnect();
    await d.bind();
    await tap('允许分享');
    expect(sharing.selected, ValleyShareMode.off);
    expect(find.text(const FishingFailure('changed').message), findsOneWidget);
    await tap('设置主动分享');
    await tap('允许分享');
    expect(sharing.selected, ValleyShareMode.fishing);
    await tap('关闭主动分享');
    await tap('设置主动分享');
    await tap('也允许分享日常结果');
    await tap('允许分享');
    expect(sharing.selected, ValleyShareMode.results);
    await tap('关闭主动分享');
    expect(sharing.selected, ValleyShareMode.off);
  });
}
