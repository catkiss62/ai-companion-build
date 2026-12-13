import 'package:ai_companion_localfirst/core/models/chat_language_variant.dart';
import 'package:ai_companion_localfirst/core/presentation/app_theme.dart';
import 'package:ai_companion_localfirst/core/presentation/whale_motion.dart';
import 'package:ai_companion_localfirst/features/chat/relationship_horizon.dart';
import 'package:ai_companion_localfirst/features/home/memory_galaxy_button.dart';
import 'package:ai_companion_localfirst/widgets/create_room_button.dart';
import 'package:ai_companion_localfirst/features/immersive/immersive_room_page.dart'
    show immersiveRailPink;
import 'package:ai_companion_localfirst/widgets/immersive_room_app_bar.dart';
import 'package:ai_companion_localfirst/widgets/whale_chat_controls.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'room pink is scoped to its language and toggle, with identical metrics',
    (tester) async {
      Future<void> show(Color? accent) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: CompanionAppTheme.dark(),
            home: Scaffold(
              body: Row(
                children: [
                  SpeechLanguageRail(
                    children: [
                      for (final lang in ChatLanguage.values)
                        SpeechLanguageOption(
                          language: lang,
                          selected: lang == ChatLanguage.english,
                          onPressed: () {},
                          description: (s) => s,
                          roomAccent: accent,
                        ),
                    ],
                  ),
                  const SizedBox(width: SpeechLanguageRail.toggleSpacing),
                  ChatHeaderToggle(
                    active: true,
                    message: '切换',
                    onPressed: () {},
                    roomAccent: accent,
                    child: const Text('NSFW'),
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      Color? selected() => tester.widget<Text>(find.text('EN')).style?.color;
      ButtonStyle toggle() =>
          tester.widget<OutlinedButton>(find.byType(OutlinedButton)).style!;
      Rect face() => tester.getRect(find.byType(OutlinedButton));
      Rect rail() => tester.getRect(find.byType(SpeechLanguageRail));
      await show(null);
      final a = rail(), b = face();
      expect(selected(), const Color(0xffebdcff));
      expect(toggle().foregroundColor!.resolve({}), isNot(immersiveRailPink));
      await show(immersiveRailPink);
      expect(immersiveRailPink, const Color(0xfff472b6));
      expect(selected(), immersiveRailPink);
      expect(toggle().foregroundColor!.resolve({}), immersiveRailPink);
      expect(
        toggle().backgroundColor!.resolve({}),
        immersiveRailPink.withValues(alpha: .10),
      );
      expect(
        toggle().side!.resolve({})!.color,
        immersiveRailPink.withValues(alpha: .58),
      );
      final highlight = tester.widget<AnimatedContainer>(
        find
            .ancestor(
              of: find.text('EN'),
              matching: find.byType(AnimatedContainer),
            )
            .first,
      );
      expect(
        (highlight.decoration as BoxDecoration).color,
        immersiveRailPink.withValues(alpha: .20),
      );
      expect(rail(), a);
      expect(face(), b);
      await show(null);
      expect(selected(), const Color(0xffebdcff));
    },
  );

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
        builder: (context, child) => WhaleMotionHost(
          child: MediaQuery(
            data: MediaQuery.of(context).copyWith(accessibleNavigation: true),
            child: child!,
          ),
        ),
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
      final nextSea = await pixels(sea);
      expect(listEquals(firstSea, nextSea), isFalse);
      // Above the waves, left of the moving whale, over the first large star.
      // Wave motion alone must not satisfy this check.
      await tester.pump(const Duration(seconds: 2));
      final dimStar = await pixels(sea);
      var strongest = 0;
      for (var y = 17; y < 29; y++) {
        for (var x = 188; x < 200; x++) {
          final offset = 4 * (320 * y + x);
          final change = (firstSea[offset] - dimStar[offset]).abs();
          if (change > strongest) strongest = change;
        }
      }
      expect(strongest, greaterThan(50));
      // Sample open sky, above the tail and away from the star centers.
      int red(Uint8List frame, int x, int y) => frame[4 * (320 * y + x)];
      await tester.pump(const Duration(milliseconds: 1320));
      final dim = await pixels(sea);
      expect(red(nextSea, 234, 14), greaterThan(red(dim, 234, 14) + 20));
      expect(red(nextSea, 112, 14), red(dim, 112, 14));
      await tester.pump(const Duration(milliseconds: 2680));
      final bright = await pixels(sea);
      expect(red(bright, 234, 14), closeTo(red(nextSea, 234, 14), 2));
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
