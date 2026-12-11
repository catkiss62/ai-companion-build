import 'dart:async';

import 'package:ai_companion_localfirst/features/singing/singing_request.dart';
import 'package:ai_companion_localfirst/features/singing/singing_request_panel.dart';
import 'package:ai_companion_localfirst/widgets/microphone_icon.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> openPanel(WidgetTester tester, SubmitSongRequest onSubmit,
    {SingingRequest? groupRequest}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () =>
                showSingingRequestPanel(context, onSubmit: onSubmit, groupRequest: groupRequest),
            child: const Text('打开'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('打开'));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('群申请可退出不发送，切换到翻唱链接后确认才提交', (tester) async {
    final sent = <SingingRequest>[];
    await openPanel(tester, (text, request, committed) async {
      sent.add(request);
      return true;
    }, groupRequest: const SingingRequest('晴窗', artist: '原唱', aCappella: true));
    expect(find.text('晴窗'), findsOneWidget);
    expect(find.text('原唱'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.close));
    await tester.pumpAndSettle();
    expect(sent, isEmpty);
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('分享链接'));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, '歌曲链接或 BV 号'), 'BV17x411w7KC');
    expect(sent, isEmpty);
    await tester.ensureVisible(find.text('确认制作'));
    await tester.tap(find.text('确认制作'));
    await tester.pumpAndSettle();
    expect(sent.single.sourceLink, contains('BV17x411w7KC'));
    expect(sent.single.title, '晴窗');
    expect(sent.single.artist, isEmpty);
    expect(sent.single.aCappella, isTrue);
  });

  testWidgets('按歌名保留独立歌手、清唱，正文提交后立即收起', (tester) async {
    String? message;
    SingingRequest? song;
    final finishReply = Completer<bool>();
    await openPanel(tester, (text, request, committed) {
      message = text;
      song = request;
      committed();
      return finishReply.future;
    });
    expect(find.byType(MicrophoneIcon), findsOneWidget);
    await tester.tap(find.text('发送点歌'));
    await tester.pump();
    expect(find.text('请输入歌名。'), findsOneWidget);
    expect(song, isNull);
    await tester.enterText(
      find.widgetWithText(TextField, '歌名'),
      '烂奇迹（不小心惹了上帝）',
    );
    await tester.enterText(find.widgetWithText(TextField, '歌手（选填）'), '杨羊烊');
    await tester.tap(find.text('清唱'));
    await tester.tap(find.text('发送点歌'));
    await tester.pumpAndSettle();
    expect(find.text('发送点歌'), findsNothing);
    expect(song?.title, '烂奇迹（不小心惹了上帝）');
    expect(song?.artist, '杨羊烊');
    expect(song?.aCappella, true);
    expect(message, '清唱杨羊烊的《烂奇迹（不小心惹了上帝）》');
    finishReply.complete(true);
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('自选起止与清唱独立提交，范围无效留在面板', (tester) async {
    SingingRequest? song;
    String? message;
    await openPanel(tester, (text, request, _) async {
      song = request;
      message = text;
      return true;
    });
    await tester.enterText(find.widgetWithText(TextField, '歌名'), '红豆');
    await tester.tap(find.text('自选片段'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.widgetWithText(TextFormField, '开始（分:秒）'),
      '0:50',
    );
    await tester.enterText(
      find.widgetWithText(TextFormField, '结束（分:秒）'),
      '0:20',
    );
    await tester.ensureVisible(find.text('发送点歌'));
    await tester.tap(find.text('发送点歌'));
    await tester.pumpAndSettle();
    expect(song, isNull);
    expect(find.textContaining('结束时间要晚于'), findsOneWidget);
    await tester.enterText(
      find.widgetWithText(TextFormField, '结束（分:秒）'),
      '1:20',
    );
    expect(find.text('人声升八度'), findsNothing);
    await tester.tap(find.text('清唱'));
    await tester.ensureVisible(find.text('发送点歌'));
    await tester.tap(find.text('发送点歌'));
    await tester.pumpAndSettle();
    expect(song?.segmentMode, 'custom');
    expect(song?.segmentStartMs, 50000);
    expect(song?.segmentEndMs, 80000);
    expect(song?.aCappella, true);
    expect(song?.pitchMode, 'original');
    expect(message, '清唱《红豆》，只唱0:50到1:20');
  });

  testWidgets('分享链接页仅发送规范链接，失败可保留输入重发', (tester) async {
    final requests = <SingingRequest>[];
    final texts = <String>[];
    await openPanel(tester, (text, request, committed) async {
      requests.add(request);
      texts.add(text);
      return requests.length == 2;
    });
    await tester.enterText(find.widgetWithText(TextField, '歌名'), '另一首歌');
    await tester.tap(find.text('分享链接'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.widgetWithText(TextField, '歌曲链接或 BV 号'),
      '没有分享链接',
    );
    await tester.tap(find.text('发送点歌'));
    await tester.pumpAndSettle();
    expect(requests, isEmpty);
    const share = '复制打开哔哩哔哩 https://www.bilibili.com/video/BV17x411w7KC/?p=2';
    await tester.enterText(find.widgetWithText(TextField, '歌曲链接或 BV 号'), share);
    await tester.tap(find.text('发送点歌'));
    await tester.pumpAndSettle();
    expect(find.text('点歌未送达，请稍后重试。'), findsOneWidget);
    expect(requests.single.sourceLink, contains('BV17x411w7KC'));
    expect(requests.single.sourceLink, contains('p=2'));
    expect(requests.single.title, isEmpty);
    expect(requests.single.aCappella, false);
    expect(texts.single, isNot(contains('复制打开哔哩哔哩')));
    await tester.enterText(find.widgetWithText(TextField, '歌名（选填）'), '烂奇迹');
    await tester.tap(find.text('发送点歌'));
    await tester.pumpAndSettle();
    expect(requests, hasLength(2));
    expect(requests.last.title, '烂奇迹');
    final copied = SingingRequest.parse(texts.last)!;
    expect(copied.title, '烂奇迹');
    expect(copied.sourceLink, requests.last.sourceLink);
    expect(find.text('发送点歌'), findsNothing);
  });
}
