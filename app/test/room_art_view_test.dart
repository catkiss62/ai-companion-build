import 'dart:convert';
import 'dart:typed_data';

import 'package:ai_companion_localfirst/core/immersive/room_art_engine.dart';
import 'package:ai_companion_localfirst/core/immersive/room_art_service.dart';
import 'package:ai_companion_localfirst/core/immersive/room_art_settings.dart';
import 'package:ai_companion_localfirst/features/immersive/room_art_view.dart';
import 'package:ai_companion_localfirst/widgets/action_tint_text.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _Service implements RoomArtService {
  @override
  ArtMap settings = RoomArtSettings.defaults()..['mode'] = 'manual';
  final batches = <ArtMap>[];
  final drawn = <String>[];
  final retried = <int>[];
  final loaded = <String>[];

  @override
  Future<Uint8List?> image(String messageId, int after) async {
    loaded.add('$messageId/$after');
    return null;
  }

  @override
  List<ArtMap> batchesFor(String messageId) => batches;

  @override
  List<String> paragraphs(String text) => text.split('\n');

  @override
  bool busy(String messageId, int after, {bool plan = false}) => false;

  @override
  Future<void> retry(String messageId, int start) async {
    retried.add(start);
  }

  @override
  Future<void> draw(String messageId, int after,
      {List<ArtMap>? outfits, bool reframe = false}) async {
    drawn.add('$messageId/$after/${outfits?.first['mode'] ?? 'default'}/$reframe');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Widget _shell(_Service art, {bool interactive = true}) => MaterialApp(
  home: Scaffold(
    body: SingleChildScrollView(
      child: RoomArtBody(
        art: art, messageId: 'turn-1',
        source: '开头\n结尾', display: '开头\n结尾', interactive: interactive,
      ),
    ),
  ),
);

void main() {
  test('room settings round-trip both presets independently without credentials', () {
    final defaults = RoomArtSettings.defaults();
    expect(defaults['mode'], 'off');
    expect(defaults['style'], 'cute');
    for (final id in RoomArtSettings.styles.keys) {
      expect(defaults['${id}Look'], contains('adult woman'));
      expect(defaults['${id}Look'], isNot(contains('off shoulder')));
      expect(defaults['${id}Outfit'], contains('off shoulder'));
      expect(defaults['${id}Negative'], isNot(contains('adult proportions')));
      expect(defaults['${id}Artists'], isNot(contains('solo')));
    }
    final raw = jsonDecode(jsonEncode({
      ...defaults,
      'style': 'mature', 'mode': 'auto', 'playerLook': 'brown hair',
      'cuteLook': 'look A', 'matureLook': 'look B',
      'matureArtists': 'style B', 'matureNegative': '', 'matureOutfit': 'coat',
      'width': '1024', 'height': 1001, 'scale': '0.1', 'steps': -1,
      'sampler': '', 'quality': false, 'key': 'discard',
    })) as ArtMap;
    final cfg = RoomArtSettings.normalize(raw);
    expect(cfg['look'], 'look B');
    expect(cfg['outfit'], 'coat');
    expect(cfg['artists'], 'style B');
    expect(cfg['negative'], '');
    expect(cfg['width'], 1024);
    expect(cfg['height'], 1216);
    expect(cfg['steps'], 23);
    expect(cfg['scale'], 0.1);
    expect(cfg['sampler'], 'k_euler_ancestral');
    expect(cfg['quality'], isFalse);
    expect(cfg['playerLook'], 'brown hair');
    expect(cfg.containsKey('key'), isFalse);
    expect(RoomArtSettings.normalize({...cfg, 'style': 'cute'})['look'], 'look A');
    expect(RoomArtSettings.normalize({'mode': 'invalid', 'style': 'chibi'}), defaults);
  });

  testWidgets('mode and both presets stay editable on a narrow screen', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 800);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    ArtMap? saved;
    await tester.pumpWidget(MaterialApp(
      initialRoute: '/illustration',
      home: const Scaffold(),
      routes: {
        '/illustration': (_) => RoomArtSettingsPage(
          settings: RoomArtSettings.defaults(),
          save: (v) async { saved = v; },
          translate: (s, _) async => s,
        ),
      },
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('手动'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('cuteLook')), '成人插画 A');
    final mature = find.text('成熟画风');
    await tester.ensureVisible(mature);
    await tester.tap(mature);
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('matureLook')), '成人插画 B');
    await tester.tap(find.text('保存插图设置'));
    await tester.pumpAndSettle();
    expect(saved?['mode'], 'manual');
    expect(saved?['cuteLook'], '成人插画 A');
    expect(saved?['look'], '成人插画 B');
    expect(tester.takeException(), isNull);
  });

  testWidgets('retry keeps a custom outfit; disabled mode still reads saved art once', (tester) async {
    final art = _Service();
    final scene = <String, dynamic>{
      'after': 1, 'note': '等雨停', 'scene': 'park', 'error': '出图失败',
      'outfitDraft': <ArtMap>[{'mode': 'custom', 'text': 'blue coat'}],
      'chars': <ArtMap>[{'name': '小鲸鱼', 'outfit': ['coat']}],
    };
    art.batches.add({'start': 1, 'end': 2, 'scenes': [scene]});
    await tester.pumpWidget(_shell(art));
    await tester.tap(find.text('重试生图'));
    await tester.pumpAndSettle();
    expect(art.drawn, ['turn-1/1/custom/false']);
    art.settings['mode'] = 'off';
    scene['saved'] = true;
    scene['revision'] = 1;
    await tester.pumpWidget(_shell(art));
    await tester.pumpAndSettle();
    await tester.pumpWidget(_shell(art));
    await tester.pumpAndSettle();
    expect(art.loaded, ['turn-1/1']);
    expect(find.text('图片文件缺失'), findsOneWidget);
    expect(find.text('重试生图'), findsNothing);
    expect(art.drawn, hasLength(1));
  });

  testWidgets('inline scenes bind to the correct paragraph; disabled mode never schedules', (tester) async {
    final art = _Service();
    art.batches.add({
      'start': 1, 'end': 2,
      'scenes': <ArtMap>[
        {
          'after': 1, 'note': '雨伞', 'scene': 'umbrella', 'unconfirmed': true,
          'chars': <ArtMap>[
            {'name': '小鲸鱼', 'outfit': ['coat']},
          ],
        },
      ],
    });
    await tester.pumpWidget(_shell(art));
    expect(art.drawn, isEmpty);
    expect(find.textContaining('可能再次计费'), findsOneWidget);
    expect(find.byType(NovelTintText), findsNWidgets(2));
    final button = find.text('点击生图');
    final paragraphs = find.byType(NovelTintText);
    expect(tester.getTopLeft(button).dy, greaterThan(tester.getTopLeft(paragraphs.first).dy));
    expect(tester.getTopLeft(button).dy, lessThan(tester.getTopLeft(paragraphs.last).dy));
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(art.drawn, ['turn-1/1/default/false']);
    await tester.tap(find.text('本幕穿着'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'blue coat');
    await tester.pumpAndSettle();
    await tester.tap(find.text('用这套穿着生图'));
    await tester.pumpAndSettle();
    expect(art.drawn.last, 'turn-1/1/custom/false');
    await tester.pumpWidget(_shell(art, interactive: false));
    expect(button, findsNothing);
    expect(find.byType(NovelTintText), findsOneWidget);
    art.batches[0] = {'start': 1, 'end': 2, 'error': '分镜失败'};
    await tester.pumpWidget(_shell(art));
    await tester.tap(find.text('重新分析插图'));
    await tester.pumpAndSettle();
    expect(art.retried, [1]);
    art.settings['mode'] = 'off';
    await tester.pumpWidget(_shell(art));
    expect(find.text('重新分析插图'), findsNothing);
    expect(art.drawn.length, 2);
  });
}
