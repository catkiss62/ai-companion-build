/// A body explicitly addressed to a fish may be sent without the ordinary
/// six-character echo veto. Never apply that exemption to surrounding chat.
abstract final class IslandRelay {
  static bool validBody(String body, Object? proposed) {
    if (body.isEmpty ||
        proposed is! String ||
        proposed.runes.length > 60 ||
        body.runes.length > 60) {
      return false;
    }
    // Preserve dates, place, negations and the question itself. A question
    // ending in 吗 retains its meaning if the owner used a full stop.
    String content(String value) => value
        .trim()
        .replaceFirst(RegExp(r'[。！!？?~～.]+$'), '')
        .replaceFirst(RegExp(r'[呀啦哦哟]$'), '')
        .trim();
    final expected = content(body);
    if (expected.isEmpty || expected != content(proposed)) return false;
    final question = RegExp(r'[?？]');
    return question.hasMatch(body) == question.hasMatch(proposed) ||
        RegExp('吗|么|嘛|哪|什么|多久|几点|如何|怎么|谁|能不能|要不要|有没有|是不是').hasMatch(expected);
  }
}

/// A successful phone POST can still contain a rejected invitation. Derive
/// only facts the app itself has confirmed, never from free-form model text
/// or the server's optional explanation. This lives for one private turn.
class IslandSocialEvidence {
  IslandSocialEvidence(this.operation, this.recipient, String result)
    : cancelled = operation == 'cancel_meet' && result.startsWith('岛服确认已取消与'),
      invited = operation == 'meet' && result.startsWith('已发出见面邀请，'),
      sent = switch (operation) {
        'phone' => result.startsWith('岛服确认已提交私信。'),
        'hi' =>
          result.startsWith('岛服确认已提交招呼。') || result.startsWith('岛服确认已提交打招呼。'),
        'meet' =>
          result.startsWith('已发出见面邀请，') ||
              result.startsWith('岛服确认已发出私信，') ||
              result.startsWith('私信发出去了，但没有约成。'),
        _ => false,
      };

  final String operation, recipient;
  final bool cancelled, invited, sent;

  static final _dispatched = RegExp(
    r'(?:回(?:复|应)?|发(?:送|出|过|好|过去|出去)?|传达|发私信|私信|说|打过招呼)(?:成功|完毕|完成|过了?|好了|了|啦|咯|喽)|'
    r'(?:刚刚|刚才|已经|已|刚)(?:给.{1,18}?)?(?:发出|发了|发过|回复|传达|私信|发送|回过)|'
    r'(?:消息|私信|邀请|邀约|招呼)(?:已|已经)?(?:发|发送|送达|传达)(?:出去了?|出去|完毕|成功|好了|了|啦)',
  );
  static final _revoked = RegExp(
    r'(?:取消|撤销|撤回|撤掉|撤了|退掉|推掉)(?:成功|掉|好)?(?:了|啦|咯|喽|成功)|(?:已|已经)(?:取消|撤销|撤回|撤掉)|(?:约定|见面|邀约).{0,6}(?:没了|不作数了)',
  );
  static final _agreement = RegExp(
    r'(?:同意|答应|接受(?:了)?邀请|约成|约好|说定|说好|收到|读过|看过|回复我|回我)(?:了|啦|咯|喽)|'
    r'(?:已|已经|都)(?:同意|接受|答应|约好|约成|收到|看过|读|回我|回复我)|'
    r'(?:对方|她|他|那边|[一-龥]{1,12})(?:说|回复说?|回我说?)(?:可以|没问题|好呀|好的|好啊|行|谢谢|收到|同意)|'
    r'答应(?:今晚|明天|今天|一起|去|来)|(?:答应|同意)和我|已经定好了|一言为定',
  );
  static final _invite = RegExp('邀请|邀约|约见|见面请求|约人');
  static final _waiting = RegExp(
    '等.{0,6}(?:答应|同意|接受|确认邀约|确认见面)|(?:邀请|邀约).{0,10}等.{0,5}(?:回复|答复)',
  );
  static final _negative = RegExp(
    r'还没|没能|没有|未能|并未|尚未|不确定|还不能|还不知道|不代表|无法|没(?:发|送|回|说|约|成功|取消|撤|答应|同意)|失败|未(?:确认|发|约|取消|收到)|未办成|拒绝|待核实',
  );
  static final _peer = RegExp(
    r'(?:给|向|和|跟|与|替)([^，。！?？\s]{1,16}?)(?=发|回|打招呼|说过|的?(?:见面|约定|邀约|约已|约取))|'
    r'(?:回复了|回了|发给了?|私信了)([^，。！？\s]{1,16}?)(?:的(?:消息|私信)|啦|了|呀|哦|吧)?$|'
    r'^(?!.*(?:跟|和|与|给|向))([^，。！？\s]{1,16}?)(?:那边|的约定|的邀约)',
  );

  static bool claimsSent(String text) =>
      _dispatched.hasMatch(text) && !_negative.hasMatch(text);

  bool _otherPeer(String clause) {
    for (final match in _peer.allMatches(clause)) {
      final name = (match[1] ?? match[2] ?? match[3]!).replaceFirst(
        RegExp(r'(?:已经|刚才|刚刚|刚|也|都|已)$'),
        '',
      );
      if (name == recipient ||
          name.isEmpty ||
          RegExp(
            r'^(?:你|我|她|他|它|那位朋友|对方|朋友|这条|私信|消息|一条|条消息|这位朋友)$',
          ).hasMatch(name)) {
        continue;
      }
      return true;
    }
    return false;
  }

  bool contradicts(String text) {
    if (!invited && _waiting.hasMatch(text)) return true;
    for (final raw in text.split(RegExp('[，,。！!？?；;、\\n]|不过|但是|可是'))) {
      final clause = raw.trim();
      if (clause.isEmpty) continue;
      if (_negative.hasMatch(clause)) {
        if (cancelled && RegExp('没(?:有|能)?取消|取消失败|没撤').hasMatch(clause)) {
          return true;
        }
        if (sent && RegExp('没(?:有|能)?发(?:出|送)|发送失败|没发成').hasMatch(clause)) {
          return true;
        }
        continue;
      }
      if (_agreement.hasMatch(clause)) return true;
      final withdrawn = _revoked.hasMatch(clause);
      if (withdrawn && !cancelled) return true;
      final delivered = _dispatched.hasMatch(clause);
      if (delivered && (!sent || !invited && _invite.hasMatch(clause))) {
        return true;
      }
      if ((withdrawn || delivered) && _otherPeer(clause)) return true;
    }
    return false;
  }
}
