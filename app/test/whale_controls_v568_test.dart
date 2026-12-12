import 'package:ai_companion_localfirst/core/models/chat_language_variant.dart';
import 'package:ai_companion_localfirst/core/presentation/app_theme.dart';
import 'package:ai_companion_localfirst/core/presentation/whale_motion.dart';
import 'package:ai_companion_localfirst/features/chat/relationship_horizon.dart';
import 'package:ai_companion_localfirst/features/home/memory_galaxy_button.dart';
import 'package:ai_companion_localfirst/widgets/create_room_button.dart';
import 'package:ai_companion_localfirst/widgets/immersive_room_app_bar.dart';
import 'package:ai_companion_localfirst/widgets/whale_chat_controls.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final width in [320.0, 412.0]) {
    testWidgets('room rail keeps the chat gap and larger tap area at $width', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(Size(width, 660));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      var taps = 0;
      ChatLanguage? selection;
      Widget page(bool enabled) => MaterialApp(
        theme: CompanionAppTheme.dark(),
        home: Scaffold(
          appBar: ImmersiveRoomAppBar(
            controls: [
              SpeechLanguageRail(
                children: [
                  for (final language in ChatLanguage.values)
                    SpeechLanguageOption(
                      language: language,
                      selected: language == ChatLanguage.chinese,
                      description: (label) => label,
                      onPressed: () => selection = language,
                    ),
                ],
              ),
              ChatHeaderToggle(
                active: enabled,
                message: '切换',
                onPressed: enabled ? () => taps++ : null,
                child: const Text('NSFW'),
              ),
            ],
            actions: [
              IconButton(onPressed: () {}, icon: const Icon(Icons.more_vert)),
            ],
          ),
        ),
      );
      await tester.pumpWidget(page(true));
      final rail = tester.getRect(find.byType(SpeechLanguageRail));
      final toggle = tester.getRect(find.byType(ChatHeaderToggle));
      final face = tester.getRect(find.widgetWithText(OutlinedButton, 'NSFW'));
      expect(rail.height, 44);
      expect(toggle.height, 44);
      expect(face.height, 24);
      expect(face.left - rail.right, 7);
      expect(rail.center.dy, face.center.dy);
      await tester.tapAt(toggle.topCenter + const Offset(0, 4));
      expect(taps, 1);
      await tester.tapAt(toggle.center);
      expect(taps, 2);
      final english = tester.getRect(
        find.widgetWithText(SpeechLanguageOption, 'EN'),
      );
      await tester.tapAt(english.bottomCenter - const Offset(0, 4));
      expect(selection, ChatLanguage.english);
      await tester.pumpWidget(page(false));
      await tester.tapAt(toggle.topCenter + const Offset(0, 4));
      await tester.tapAt(toggle.center);
      expect(taps, 2);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('creation stays disabled while the room is being prepared', (
    tester,
  ) async {
    var taps = 0;
    for (final enabled in [false, true]) {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            floatingActionButton: CreateRoomButton(
              onPressed: enabled ? () => taps++ : null,
              label: enabled ? '新建房间' : '创建中',
            ),
          ),
        ),
      );
      final button = find.byType(FloatingActionButton);
      expect(
        tester.widget<FloatingActionButton>(button).shape,
        isA<StadiumBorder>(),
      );
      await tester.tapAt(tester.getCenter(button));
      expect(taps, enabled ? 1 : 0);
    }
  });

  testWidgets(
    'waves and planets move, text stays still, motion can be stopped',
    (tester) async {
      final old = WhaleMotion.preference.value;
      addTearDown(() => WhaleMotion.preference.value = old);
      final sea = GlobalKey(), sky = GlobalKey();
      var builds = 0;
      final page = MaterialApp(
        builder: (_, child) => WhaleMotionHost(child: child!),
        home: Scaffold(
          body: SizedBox(
            width: 320,
            child: Column(
              children: [
                RepaintBoundary(
                  key: sea,
                  child: RelationshipHorizon(
                    child: SizedBox(
                      height: 85,
                      child: Builder(
                        builder: (_) {
                          builds++;
                          return const Align(
                            alignment: Alignment.centerLeft,
                            child: Text('126'),
                          );
                        },
                      ),
                    ),
                  ),
                ),
                RepaintBoundary(
                  key: sky,
                  child: MemoryGalaxyButton(onPressed: () {}),
                ),
              ],
            ),
          ),
        ),
      );
      Future<Uint8List> pixels(GlobalKey key) async {
        final box =
            key.currentContext!.findRenderObject() as RenderRepaintBoundary;
        final bytes = await tester.runAsync(() async {
          final image = await box.toImage();
          try {
            return (await image.toByteData())!.buffer.asUint8List();
          } finally {
            image.dispose();
          }
        });
        return bytes!;
      }

      WhaleMotion.preference.value = true;
      await tester.pumpWidget(page);
      await tester.pump();
      final firstSea = await pixels(sea), firstSky = await pixels(sky);
      final day = tester.getRect(find.text('126'));
      final name = tester.getRect(find.text('记忆星谷'));
      final initialBuilds = builds;
      await tester.pump(const Duration(milliseconds: 1600));
      expect(listEquals(firstSea, await pixels(sea)), isFalse);
      expect(listEquals(firstSky, await pixels(sky)), isFalse);
      expect(tester.getRect(find.text('126')), day);
      expect(tester.getRect(find.text('记忆星谷')), name);
      expect(builds, initialBuilds);
      WhaleMotion.preference.value = false;
      await tester.pumpAndSettle();
      final pausedSea = await pixels(sea), pausedSky = await pixels(sky);
      await tester.pump(const Duration(seconds: 2));
      expect(listEquals(pausedSea, await pixels(sea)), isTrue);
      expect(listEquals(pausedSky, await pixels(sky)), isTrue);
      expect(tester.binding.transientCallbackCount, 0);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
