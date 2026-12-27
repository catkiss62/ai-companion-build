import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/features/fishbowl/island_photos.dart';
import 'package:ai_companion_localfirst/features/fishbowl/island_songs.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('a paused seek waits out an older poll without replay or another download', (tester) async {
    const channel = MethodChannel('ai_companion/singing_playback');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    final poll = Completer<Map<String, Object>>();
    const state = {'playing': false, 'duration': 100000, 'position': 0};
    var loads = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'state') return poll.future;
      return state;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(MaterialApp(home: IslandSongPlayer(
      title: '海风',
      load: () async {
        loads++;
        return [73, 68, 51, 0];
      },
      current: () async => true,
    )));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(calls.last.method, 'state');
    final slider = find.byType(Slider);
    final drag = await tester.startGesture(tester.getCenter(slider));
    await drag.moveBy(const Offset(35, 0));
    await tester.pump();
    expect(tester.widget<Slider>(slider).value, greaterThan(50000));
    expect(calls.where((c) => c.method == 'seek'), isEmpty);
    await drag.up();
    await tester.pump();
    poll.complete(state);
    await tester.pump();
    final seek = calls.singleWhere((c) => c.method == 'seek');
    expect(seek.arguments['position'], inInclusiveRange(50001, 100000));
    expect(seek.arguments['session'], calls.first.arguments['session']);
    expect(calls.where((c) => c.method == 'play'), isEmpty);
    expect(loads, 1);
    expect(find.byTooltip('播放'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(calls.last.method, 'close');
  });

  testWidgets('album grid loads previews only and requests originals on selection and swipe', (tester) async {
    final previews = <int>[], originals = <int>[];
    final image = base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGOorq7+DwAFVwJxpcMgLAAAAABJRU5ErkJggg==');
    var valid = true;
    final album = IslandOnlineAlbum([
      for (var i = 0; i < 60; i++)
        IslandOnlinePhoto('照片$i', false, (thumb) async {
          (thumb ? previews : originals).add(i);
          return image;
        }),
    ], () async => valid);
    await tester.pumpWidget(MaterialApp(home: IslandPhotosPage(load: () async => album)));
    await tester.pump();
    await tester.pump();
    expect(previews.length, inInclusiveRange(1, 30));
    expect(originals, isEmpty);
    await tester.tapAt(tester.getTopLeft(find.byType(GridView)) + const Offset(50, 50));
    await tester.pump();
    await tester.pump();
    expect(originals, [0]);
    expect(find.text('1 / 60'), findsOneWidget);
    // Let the engine decode the actual PNG, then swipe over the zoomable
    // image itself, rather than swiping an empty loading page.
    for (var tries = 0; tries < 50 && find.byType(InteractiveViewer).evaluate().isEmpty; tries++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
    expect(find.byType(InteractiveViewer), findsOneWidget);
    expect(find.text('保存到手机相册'), findsOneWidget);
    await tester.fling(find.byType(PageView), const Offset(-630, 0), 1000);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 650));
    await tester.pump();
    expect(originals, [0, 1]);
    expect(find.text('2 / 60'), findsOneWidget);
    valid = false;
    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
    expect(find.byType(PageView), findsNothing);
    expect(find.textContaining('同步状态已变化'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('record management stays in singing while local libraries move to backups', () {
    String read(String path) => File('lib/features/$path.dart').readAsStringSync();
    final records = read('singing/singing_records_page');
    expect(records, contains('导入模型包'));
    expect(records, isNot(contains('SongLibraryPage')));
    expect(records, isNot(contains('SongBackupPage')));
    expect(read('more/companion_domains_page'), isNot(contains('SongBackupPage')));
    expect(read('transfer/transfer_page'), contains('图片库与歌曲库'));
    for (final path in [
      'singing/singing_records_page', 'transfer/transfer_page', 'settings/capability_help_page',
    ]) {
      expect(read(path), isNot(contains('歌曲云端备份')));
      expect(read(path), isNot(contains('唱歌记录 → 本地歌曲库')));
    }
  });
}
