import 'package:ai_companion_localfirst/core/ai/message_language_variant_service.dart';
import 'package:ai_companion_localfirst/core/models/chat_language_variant.dart';
import 'package:ai_companion_localfirst/core/models/chat_segment.dart';
import 'package:ai_companion_localfirst/core/tts/tts_structured_stream_parser.dart';
import 'package:ai_companion_localfirst/core/tts/tts_text_processor.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('dialogue survives inner quotes, chunk boundaries and narration', () {
    for (final inner in ['“等我！”', '「等我！」', '"等我！"', '『等我！』']) {
      final source = '「她说$inner我就站住了。」（挥手）';
      for (var split = 0; split <= source.length; split++) {
        final parser = TtsStructuredStreamParser();
        final units = [
          ...parser.add(source.substring(0, split)),
          ...parser.add(source.substring(split)),
          ...parser.finish(),
        ];
        expect(units.where((u) => u.role == TtsSpeechRole.dialogue).map((u) => u.text).join(),
            '她说$inner我就站住了。');
        expect(units.last.role, TtsSpeechRole.narration);
      }
    }
  });

  test('an interrupted nested quotation does not carry into a later turn', () {
    final parser = TtsStructuredStreamParser();
    parser.add('「“上一句');
    parser.reset();
    expect(parser.add('「下一句」（抬手）').map((u) => u.role),
        [TtsSpeechRole.dialogue, TtsSpeechRole.narration]);
  });

  test('reject wrong script in audio content or translated segments', () {
    bool accept(String value, ChatLanguage language) =>
        MessageLanguageVariantDecoder.isPlausibleText(value, language);
    const ja = ChatLanguage.japanese, en = ChatLanguage.english;
    for (final text in ['我在这里等你', 'I am here.', '안녕하세요', 'Привет']) {
      expect(accept(text, ja), isFalse, reason: text);
    }
    for (final text in ['ありがとう', '本当？', '大丈夫', '10:15', 'DeepSeekの話', 'ｺﾝﾆﾁﾊ']) {
      expect(accept(text, ja), isTrue, reason: text);
    }
    for (final text in ['あっ', 'ｺﾝﾆﾁﾊ', '中文', '안녕하세요', 'Привет']) {
      expect(accept(text, en), isFalse, reason: text);
    }
    expect(accept("I'm here!", en), isTrue);
    const variant = ChatLanguageVariant(
      messageId: 'm', language: en, content: '我在这里',
      segments: [ChatSegment(kind: ChatSegmentKind.dialogue, text: 'I am here.')],
    );
    expect(MessageLanguageVariantDecoder.isPlausibleVariant(variant, en), isFalse);
    expect(MessageLanguageVariantDecoder.isPlausibleVariant(variant, ja), isFalse);
  });
}
