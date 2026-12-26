import 'package:ai_companion_localfirst/core/models/chat_language_variant.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/chat_segment.dart';
import 'package:ai_companion_localfirst/core/storage/message_attachment_storage.dart';
import 'package:ai_companion_localfirst/core/tts/tts_playback_queue.dart';
import 'package:ai_companion_localfirst/features/chat/chat_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Widget bubble({
    required bool visible,
    required VoidCallback finished,
    required ValueChanged<bool> progress,
    bool proactive = false,
    bool foreign = false,
  }) {
    const text = '过来坐一会儿';
    const translated = 'Take a seat.';
    final message = ChatMessage(
      id: 'reply', role: 'assistant', content: text, createdAt: DateTime(2026),
      isProactive: proactive,
      segments: const [ChatSegment(kind: ChatSegmentKind.dialogue, text: text)],
      languageVariants: const {
        ChatLanguage.english: ChatLanguageVariant(
          messageId: 'reply', language: ChatLanguage.english, content: translated,
          segments: [ChatSegment(kind: ChatSegmentKind.dialogue, text: translated)],
        ),
      },
    );
    return MaterialApp(home: Scaffold(body: ChatMessageBubble(
      acceptedTurn: 1, message: message, toolOutcomes: const [],
      showForeignReplies: foreign, selectedLanguage: ChatLanguage.english,
      bubbleOpacity: 1, ttsPhase: TtsPlaybackPhase.idle,
      attachmentStorage: MessageAttachmentStorage(), onOpenAttachment: (_) {},
      animateSegments: true, typewriterPlaybackReady: visible, typewriterMs: 40,
      onEmotionChanged: (_) {}, onAnimationProgress: progress, onAnimationFinished: finished,
    )));
  }

  for (final proactive in [false, true]) {
    testWidgets('hidden chat pauses and resumes the same reply, proactive=$proactive', (tester) async {
      var characters = 0;
      var completions = 0;
      Widget row(bool ready) => bubble(
        visible: ready, proactive: proactive, finished: () => completions++,
        progress: (divider) { if (!divider) characters++; },
      );
      await tester.pumpWidget(row(true));
      await tester.pump(const Duration(milliseconds: 80));
      expect(characters, 2);
      await tester.pumpWidget(row(false));
      await tester.pump(const Duration(seconds: 1));
      expect(characters, 2);
      expect(completions, 0);
      await tester.pumpWidget(row(true));
      await tester.pump(const Duration(seconds: 1));
      expect(completions, 1);
      expect(characters, 8); // Six characters and dialogue quotes.
    });
  }

  testWidgets('a translated static reply completes after the visible frame without typing', (tester) async {
    var completions = 0;
    Widget row(bool ready) => bubble(
      visible: ready, foreign: true, finished: () => completions++,
      progress: (_) => fail('static text should not tick'),
    );
    await tester.pumpWidget(row(false));
    await tester.pump();
    expect(completions, 0);
    await tester.pumpWidget(row(true));
    expect(find.text('ENGLISH'), findsOneWidget);
    expect(completions, 1);
  });
}
