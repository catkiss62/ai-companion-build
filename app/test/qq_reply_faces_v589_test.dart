import 'package:ai_companion_localfirst/integrations/qq_private/qq_reply_parts.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'remove QQ projections and common face names from generated replies',
    () {
      expect(QqReplyParts.cleanFaces('你来啦[旺柴][捂脸]🐳'), '你来啦🐳');
      expect(QqReplyParts.cleanFaces('哈[QQ表情：[旺柴]][QQ原生表情，未提供含义]'), '哈');
      expect(QqReplyParts.cleanFaces('😄[QQ表情：微笑] [备注]'), '😄 [备注]');
      expect(QqReplyParts.cleanFaces('[QQ表情]'), isEmpty);
    },
  );

  test('keep literal brackets, citations, emoji and links', () {
    const literal =
        r'[公告] [1] [x,y] [引用] [图] [小猫猫] `[示例]` [🐳] [QQ] \[旺柴] 🐳 [旺柴](https://example.org) https://example.org/[旺柴]';
    expect(QqReplyParts.cleanFaces(literal), literal);
    expect(QqReplyParts.parse(literal), [literal]);
  });

  test(
    'a bare bracket face is identified by two Han characters, not a name list',
    () {
      expect(QqReplyParts.cleanFaces('哈哈[旺财][敲打][发怒]😄'), '哈哈😄');
      expect(QqReplyParts.cleanFaces('好[猫猫][冒泡]呀'), '好呀');
      expect(QqReplyParts.cleanFaces('我[𠀀柴]来了[🐟鱼]'), '我来了[🐟鱼]');
      expect(
        QqReplyParts.cleanFaces('哈[小狗头][A柴][a2][看看呀]'),
        '哈[小狗头][A柴][a2][看看呀]',
      );
      expect(QqReplyParts.parse('😅[旺柴]🐶<qq_next_message/>别闹[旺财]'), [
        '😅🐶',
        '别闹',
      ]);
      expect(QqReplyParts.parse('[旺财]'), ['🐶']);
    },
  );

  test('a face alone stays sendable without inventing a text-only turn', () {
    expect(QqReplyParts.cleanFaces('[旺柴]'), '🐶');
    expect(QqReplyParts.parse('[旺柴]'), ['🐶']);
    expect(QqReplyParts.parse('[QQ原生表情，未提供含义]'), ['🙂']);
    expect(QqReplyParts.parse(''), isEmpty);
    expect(QqReplyParts.parse('  <qq_next_message/>  '), isEmpty);
  });

  test(
    'drop placeholder parts and leave one usable caption for real media',
    () {
      final parts = QqReplyParts.parse('路过[旺柴]<qq_next_message/>[捂脸]');
      expect(parts.map(QqReplyParts.cleanFaces), ['路过']);
      expect(QqReplyParts.parse('WAIT[偷笑]'), ['WAIT']);
      expect(
        QqReplyParts.parse(
          '甲<qq_next_message/>乙<qq_next_message/>丙<qq_next_message/>丁',
        ),
        ['甲', '乙', '丙\n丁'],
      );
    },
  );
}
