import 'dart:io';

import 'package:ai_companion_localfirst/features/singing/singing_records_page.dart';
import 'package:ai_companion_localfirst/features/singing/singing_service.dart';
import 'package:ai_companion_localfirst/features/video/shared_video_panel.dart';
import 'package:ai_companion_localfirst/widgets/microphone_icon.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/singing_wave.dart';

const job = SingingJob(
  id: 'song',
  requestId: 'original',
  title: '红豆',
  aCappella: true,
  createdAt: 1,
  scope: '',
  attempt: 'take1',
  status: 'running',
  stage: '换声',
  progress: .43,
);

class _Songs extends SingingService {
  SingingJob? row;
  ({String id, int startMs, int endMs, bool fullSong})? selection;
  @override
  Future<void> chooseSegment(
    String id, {
    int startMs = 0,
    int endMs = 0,
    bool fullSong = false,
  }) async {
    selection = (id: id, startMs: startMs, endMs: endMs, fullSong: fullSong);
  }

  @override
  bool get hasModel => true;
  @override
  SingingJob? get progressJob => row?.active == true ? row : null;
  @override
  SingingJob? byId(String id) => row?.id == id ? row : null;
  @override
  SingingJob? forRequest(String requestId) =>
      requestId == 'replay' || requestId == row?.requestId ? row : null;
  void update(SingingJob? value) {
    row = value;
    notifyListeners();
  }
}

void main() {
  testWidgets('视频和唱歌并发时共用左侧位置，各自结束时独立收起', (tester) async {
    final video = SharedVideoTask()
      ..phase = 'running'
      ..percent = 65;
    final songs = _Songs()..update(job);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Stack(
            children: [
              Positioned(
                top: 5,
                left: 14,
                child: Column(
                  children: [
                    SharedVideoProgress(task: video),
                    SingingProgress(service: songs),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
    final movieIcon = find.byIcon(Icons.video_library_outlined);
    final micIcon = find.byType(MicrophoneIcon);
    expect(tester.getSize(micIcon), const Size.square(14));
    expect(tester.getSize(movieIcon), tester.getSize(micIcon));
    final first = tester.getTopLeft(movieIcon);
    final second = tester.getTopLeft(micIcon);
    expect(first.dx, second.dx);
    expect(first.dy, lessThan(second.dy));
    expect(find.text('65%'), findsOneWidget);
    expect(find.text('43%'), findsOneWidget);
    video.phase = 'completed';
    video.notifyListeners();
    await tester.pump();
    expect(movieIcon, findsNothing);
    expect(tester.getTopLeft(micIcon), first);
    songs.update(null);
    await tester.pump();
    expect(micIcon, findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    video.dispose();
    songs.dispose();
  });

  testWidgets('重发卡和助手交付卡只显示对应的可用记录与尝试', (tester) async {
    final songs = _Songs();
    final complete = job.update(
      status: 'completed',
      outputPath: '/private/song.wav',
    );
    songs.update(complete);
    Widget card(String id) => MaterialApp(
      home: Scaffold(
        body: SingingChatCard(service: songs, messageId: id),
      ),
    );
    await tester.pumpWidget(card('unrelated'));
    expect(find.text('播放'), findsNothing);
    await tester.pumpWidget(card('original'));
    expect(find.text('播放'), findsOneWidget);
    await tester.pumpWidget(card('replay'));
    expect(find.text('播放'), findsOneWidget);
    await tester.pumpWidget(card('singing-result.song.take1'));
    expect(find.text('播放'), findsOneWidget);
    songs.update(complete.update(attempt: 'take2'));
    await tester.pump();
    expect(find.text('播放'), findsNothing);
    await tester.pumpWidget(card('singing-result.song.take2'));
    expect(find.text('播放'), findsOneWidget);
    songs.update(null);
    await tester.pump();
    expect(find.text('播放'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    songs.dispose();
  });

  testWidgets('点击旧卡也会拦住时长错误的区间成品', (tester) async {
    final dir = Directory.systemTemp.createTempSync('singing-play-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/sample.wav')
      ..writeAsBytesSync(testSingingWave());
    final songs = _Songs()
      ..update(
        job.update(
          status: 'completed',
          segmentMode: 'custom',
          segmentStartMs: 40000,
          segmentEndMs: 70000,
          outputPath: file.path,
        ),
      );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingingChatCard(service: songs, messageId: 'original'),
        ),
      ),
    );
    await tester.runAsync(() => tester.tap(find.text('播放')));
    final notice = find.textContaining('时长与所选片段不符');
    for (var i = 0; i < 100 && notice.evaluate().isEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pump();
    }
    expect(notice, findsOneWidget);
    expect(find.text('下载'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    songs.dispose();
  });

  testWidgets('待选副歌由原卡选择区间或明确改整首', (tester) async {
    final songs = _Songs()
      ..update(job.update(status: 'awaiting_segment', segmentMode: 'chorus'));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingingChatCard(service: songs, messageId: 'original'),
        ),
      ),
    );
    expect(find.text('取消'), findsOneWidget);
    await tester.tap(find.text('填写起止时间'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('继续演唱'));
    await tester.pumpAndSettle();
    expect(songs.selection, isNull);
    await tester.enterText(
      find.widgetWithText(TextFormField, '开始（分:秒）'),
      '0:40',
    );
    await tester.enterText(
      find.widgetWithText(TextFormField, '结束（分:秒）'),
      '1:10',
    );
    await tester.tap(find.text('继续演唱'));
    await tester.pumpAndSettle();
    expect(songs.selection, (
      id: 'song',
      startMs: 40000,
      endMs: 70000,
      fullSong: false,
    ));
    await tester.tap(find.text('改唱整首'));
    await tester.pump();
    expect(songs.selection, (id: 'song', startMs: 0, endMs: 0, fullSong: true));
    await tester.pumpWidget(const SizedBox.shrink());
    songs.dispose();
  });

  testWidgets('失效的重发记录不提供重试，生成失败仍可重试', (tester) async {
    final songs = _Songs()..update(job.update(status: 'failed'));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingingChatCard(service: songs, messageId: 'original'),
        ),
      ),
    );
    expect(find.text('重试'), findsOneWidget);
    songs.update(job.update(status: 'failed', localChoices: ['old-recording']));
    await tester.pump();
    expect(find.text('重试'), findsNothing);
    songs.update(job.update(status: 'unavailable'));
    await tester.pump();
    expect(find.textContaining('没有可播放的成品'), findsOneWidget);
    expect(find.text('重试'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    songs.dispose();
  });
}
