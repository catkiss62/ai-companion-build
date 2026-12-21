part of 'dsh_owner.dart';

/// DSH slices the replacement string to 500 UTF-16 units. Preserve the
/// previous journal until the owner can decide what to shorten.
final class IslandRulesTooLong implements Exception {
  const IslandRulesTooLong();
}

/// Consent comes from this turn only. The official plugin still owns the quote,
/// its timestamp, the price, the final wording check, and the actual request.
extension DshOwnerConsent on DshOwner {
  static final _declineOrder = RegExp(
    r'如果|假如|假设|要是|比如|举例|等到|(?:明天|后天|下次|稍后|等会|以后)[^，,。；;！？!?]{0,10}(?:再|画|做|试)|稍等|再等等|'
    r'(?:(?:不[要用准必许想可]?|别|没让|还没|没有|无需|暂缓|暂停|取消|以后再|先不)[^，,。；;！？!?]{0,10}(?:画|做|来一套|下单|立绘|试|确认|扣|付|同意|开始))|'
    r'算了|反悔|还是不要|取消订单|换一个|等一下|先不要|先不做|先不下单|先别动|暂时别|除非|等一等|等等|先别动|等我确认|先等等|(?:^|[，,。；;！!\n])(?:先|还是|暂时)?(?:等等|别了?|不要了?|不行|不可以|不急|不了|不确认)(?:吧)?(?:$|[，,。；;！!\n])|'
    r'转述|引用|假装|前提|以内|以下|低于|不到|不超|不高于|不贵|便宜点|才画|才能画|还是等|再想|等我|之后再|才可以|要不要|能不能|可不可以|行不行|好不好|会不会|多少钱|只问|询价|问价|问问|报价多少|价格多少|费用|多贵|仅供参考|历史记录|请问|想知道|还要等|多久|怎么画|怎么做',
  );
  static final _sprite = RegExp(r'立绘|整套人物图|整套地图形象');
  static final _trial = RegExp(r'画廊|试画|试稿|报价号|画一张|画一幅');
  // A trial and its go-ahead can span two clauses. Keep both only when
  // the entire phrase consists of a trial reference and an explicit start.
  static final _trialStart = RegExp(
    r'^(?:鱼缸岛|岛上|画廊)?(?:刚才|刚刚)?(?:[这那][次张幅])?的?(?:试画|试稿)[，,\s]*'
    r'(?:(?:就)?按(?:[你她]说的|这个报价|刚才的报价)来[，,\s]*)?'
    r'(?:现在|直接|马上|就)?开始(?:了|吧|啦)?[。！!～~\s]*$',
  );
  static final _start = RegExp(
    r'画(?:吧|了吧|一|整|全|套|立绘|个|张)|做(?:一|整|全|套|立绘|吧)|来(?:一|整|全)套|'
    r'去画|可以画|开画|就画|就试|试一下|试一次|试试|试吧|重画|重新做|生成|下单|开始|'
    r'同意|确认|批准|授权|扣吧|付吧|按.{0,8}(?:来|做|画)',
  );
  static final _affirm = RegExp(
    r'^(?:嗯+|好[的啊呀吧嘞]?|可以[了的]?|行[啊吧]?|对|没问题|确认|我同意|就这(?:样|个)|就按这个|ok(?:ay)?|yes|冲|去吧|做吧|来吧|画吧|开始吧)$',
    caseSensitive: false,
  );
  static final _clause = RegExp(r'[^，,。；;！？!?\n]+[，,。；;！？!?\n]*');

  String? orderWords(String verb, Object? claimed, List<String> recent) {
    final sprite = verb == 'sprite_set';
    if (!sprite && verb != 'gallery_confirm') return null;
    if (_declineOrder.hasMatch(_masked)) return null;
    // Never allow a planner to remove a negation or select another speaker's
    // words. A model-supplied quote is only evidence for a full-set order.
    if (sprite && (claimed is! String || claimed.trim().isEmpty)) return null;
    final previous = recent.lastOrNull ?? '';
    final prompt = previous.startsWith('小鲸鱼：') ? previous : '';
    final followup =
        (sprite ? _sprite : _trial).hasMatch(prompt) &&
        (sprite ? !_trial.hasMatch(prompt) : !_sprite.hasMatch(prompt));
    final clauses = _clause.allMatches(_masked);
    // The gallery receives this text over HTTP. Keep the original approval
    // only, even if a personal aside follows without punctuation.
    final standalone = RegExp(
      r'开画吧?|画了?吧|可以画|就画吧|试试吧?|试吧|画一(?:张|幅|下)(?:试稿|试画)?|就画|去画(?!廊)|试一下|试一次|就试',
    );
    final selected = <RegExpMatch>[];
    var confirmed = false;
    var named = false;
    for (final clause in clauses) {
      final raw = clause[0]!;
      final part = raw.replaceFirst(RegExp(r'[，,。；;！？!?\s]+$'), '').trim();
      if (part.isEmpty) continue;
      final context = (sprite ? _sprite : _trial).hasMatch(part);
      final request = _start.hasMatch(part);
      final assent = _affirm.hasMatch(part);
      if (!request && !context && !assent) continue;
      if (!sprite &&
          !context &&
          !assent &&
          !part.contains(RegExp(r'画|试')) &&
          !RegExp(
            r'^(?:现在|直接|马上|就)?(?:开始|确认|同意|下单|付|扣)(?:了|吧|啦)?$',
          ).hasMatch(part)) {
        continue;
      }
      if (DshOwner._mark.hasMatch(raw) ||
          RegExp(
            r'[？?]|吗|么[，,。]|据说|有人说|(?:他|她|你)(?:刚才|之前|曾经)?说(?!的)|原话|意思是|提到|能否|还在|完成了吗|想不想',
          ).hasMatch(raw)) {
        return null;
      }
      if ((sprite ? _trial : _sprite).hasMatch(part) && !context) continue;
      if (selected.isNotEmpty && selected.last.end != clause.start) break;
      if (selected.isNotEmpty &&
          confirmed &&
          RegExp(r'[。!！\n]').hasMatch(selected.last[0]!)) {
        break;
      }
      selected.add(clause);
      named |= context;
      confirmed |= request || assent;
    }
    if (selected.isEmpty || !confirmed) return null;
    if (sprite && !named && !followup) return null;
    if (!sprite &&
        !named &&
        !followup &&
        !selected.any((c) => RegExp('画|试').hasMatch(c[0]!))) {
      return null;
    }
    final phrase = _masked
        .substring(selected.first.start, selected.last.end)
        .replaceFirst(RegExp(r'[，,；;\s]+$'), '')
        .trim();
    if (phrase.isEmpty ||
        phrase.contains('\uE000') ||
        phrase.contains('\uE001')) {
      return null;
    }
    if (!sprite) {
      final direct = standalone.firstMatch(phrase);
      if (direct != null) {
        // A suffix may qualify or withdraw the earlier "yes". Do not cut
        // a conditional approval into an unconditional one.
        final rest = phrase.substring(direct.end);
        if (RegExp(
          '再说|的话|之前|要是|前提|等我|但是|不过|还是|只是|除非|等一下|先等等|不行|不可以|禁止|取消|别|先不|暂不|稍后|之后再',
        ).hasMatch(rest)) {
          return null;
        }
        return direct.start == 0 && RegExp(r'^[。！!～~\s]*$').hasMatch(rest)
            ? phrase
            : direct[0];
      }
      // Nothing except an actual short assent should ever become the
      // owner_words sent to the gallery. Other prose stays in private chat.
      final assent = phrase.replaceFirst(RegExp(r'[。！!～~\s]+$'), '');
      if (_affirm.hasMatch(assent) || _trialStart.hasMatch(phrase)) {
        return phrase;
      }
      return RegExp(
        r'^(?:我)?(?:确认|同意)(?:这次)?试画|^试画(?:我)?(?:同意|没问题|确认)',
      ).firstMatch(assent)?[0];
    }
    if (sprite) {
      final words = (claimed as String).trim();
      if (!_masked.contains(words) ||
          !words.contains(phrase.replaceFirst(RegExp(r'[。！!]+$'), '')) &&
              !phrase.contains(words)) {
        return null;
      }
    }
    return phrase;
  }

  // The DSH clear flag always wipes the entire text. A reference to one
  // entry or a qualification after the command cannot authorize that.
  static const _wholeRules =
      r'(?:(?:鱼缸岛|鲸鱼岛|岛上|岛内|我|你|之前|原来|所有|全部)的?)*(?:行为设定|规则|(?:行为)?守则|偏好)';
  static const _erase = r'(?:清除|清空|清掉|删掉|删除|重置|撤销|取消)';
  static final _rulesClear = RegExp(
    r'^(?:(?:鱼缸岛|鲸鱼岛|岛上|请|你|帮我|麻烦|现在|直接|把|将|先|全部)[，,\s]*)*'
    '(?:$_erase$_wholeRules|$_wholeRules(?:全部|全都|都)?$_erase)'
    r'(?:一下|了|吧|掉|干净)*[。！!\s]*$',
  );
  static final _preference = RegExp(
    r'(?:记|写|加|放|存)(?:住|下|到|进|入|着|在)?.{0,8}(?:守则|规则|偏好|行为设定)|'
    r'(?:改|设|更新|补充|调整|修改|追加).{0,6}(?:守则|规则|偏好|行为设定)|'
    r'(?:守则|规则|偏好|行为设定).{0,6}(?:改|加|设|更新|补充|调整|修改|追加)|'
    r'(?:今后|以后|往后|平时|以后在岛上|从现在起|每次|每天|经常|下次起).{0,28}(?:多|少|别|记得|可以|尽量|优先|按|经常|不必|不用|去|别忘|喜欢|都|要)|'
    r'(?:有空|没事|闲着|记住|记下|记着).{0,8}(?:多去|多逛|常去|可以去)|长期偏好',
  );
  static final _readOnly = RegExp(
    r'(?:查一下|看一下|读一下|只查|只看|只读|查看|看看|打开|读读|告诉我)'
    r'[^，,。；;！？!?\n]{0,18}(?:守则|规则|偏好|行为设定|暂停|暂缓|停住|先问我|先确认)|'
    r'(?:不要|先别|别|不用|暂不|不许|没让).{0,8}(?:清|删|改|写|保存|记录|记住|加|设置|暂停|取消|重置|解除)|'
    r'[？?]|吗|能否|要不要|如果|假如|假设|比如|举例|怎么|有没有|是否|现在有|是什么|有哪些|问问|问一下',
  );
  static final _rewrite = RegExp(
    r'改成|改为|换成|换为|替换|覆盖|重写|重新写|只保留|只留下|删去|删掉|移除|删除|'
    r'(?:修改|调整|更改).{0,10}(?:守则|规则|偏好|行为设定|那条|这一条)',
  );

  // The tool replaces the whole journal. A planner may supply either the
  // merged text or just the additional preference. Keep old wording intact.
  static String _appendPreference(String old, String proposed) {
    if (old.isEmpty || proposed.contains(old)) return proposed;
    final boundary = RegExp(r'(?<=[。；！？])|[\r\n]+');
    final seen = old.split(boundary).map((s) => s.trim()).toSet();
    final added = proposed.split(boundary).map((s) => s.trim()).where(
      (s) => s.isNotEmpty && seen.add(s),
    );
    return [old, ...added].join('\n');
  }

  /// Official journal.hold is a replacement list. Only change named switches
  /// and preserve any other current pause. Reading never authorizes writing.
  Future<Map<String, dynamic>?> reviewRules(
    Map<String, dynamic> args,
    Future<({String text, bool spend, bool promise})> Function() read,
  ) async {
    if (args.isEmpty) return args;
    final clear = args['clear'] == true;
    final text = args['text'];
    final hold = args['hold'];
    final changed =
        clear || text is String && text.trim().isNotEmpty || hold is List;
    if (!changed) return <String, dynamic>{};
    final request = header.trim();
    if (_readOnly.hasMatch(request)) return null;
    final safe = <String, dynamic>{};
    ({String text, bool spend, bool promise})? snapshot;
    if (clear && _rulesClear.hasMatch(request)) safe['clear'] = true;
    if (!clear &&
        text is String &&
        text.trim().isNotEmpty &&
        _preference.hasMatch(request)) {
      var next = text.trim();
      if (!_rewrite.hasMatch(request)) {
        snapshot = await read();
        next = _appendPreference(snapshot.text.trim(), next);
      }
      if (next.length > 500) throw const IslandRulesTooLong();
      safe['text'] = next;
    }
    if (hold is List) {
      // A release applies only to the switches in its own clause. Keep
      // the last explicit direction for each, including repeated edits.
      final changes = <String, bool>{};
      for (final part in request.split(RegExp(r'[，,。；;！!\n]|然后|接着'))) {
        if (!RegExp(
          r'暂停|暂缓|停住|叫停|拦住|先停|先问我|先.{0,5}确认|必须.{0,5}确认|需要.{0,5}确认',
        ).hasMatch(part)) continue;
        final pause = !RegExp(
          r'解除|取消|关闭|清空|清掉|撤销|不用再|不再|无需|恢复',
        ).hasMatch(part);
        final spend = RegExp(r'消费|花钱|花费|付费|开销|花鲸币').hasMatch(part);
        final promise = RegExp(r'承诺|约定|答应|约见|许诺').hasMatch(part);
        final all = !spend && !promise && RegExp(r'全部|所有|都|两项|两种').hasMatch(part)
            && RegExp('暂停|暂缓|停住|拦住').hasMatch(part);
        if (spend || all) changes['spend'] = pause;
        if (promise || all) changes['promise'] = pause;
      }
      if (changes.isNotEmpty) {
        final old = snapshot ?? await read();
        final next = {if (old.spend) 'spend', if (old.promise) 'promise'};
        for (final entry in changes.entries) {
          if (entry.value != hold.contains(entry.key)) continue;
          if (entry.value) {
            next.add(entry.key);
          } else {
            next.remove(entry.key);
          }
        }
        if (next.contains('spend') != old.spend ||
            next.contains('promise') != old.promise) {
          safe['hold'] = next.toList();
        }
      }
    }
    return safe.isEmpty ? null : safe;
  }
}
