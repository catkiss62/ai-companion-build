import 'dart:math' as math;

import 'conversation_recall_policy.dart';
import 'memory_lifecycle_policy.dart';

/// Stateless rules. Calendar days are local civil dates, not 24-hour offsets.
class SpokenWindow {
  const SpokenWindow(this.from, this.until, this.topic);
  final DateTime from, until;
  final String topic;
  bool contains(DateTime value) => !value.isBefore(from) && value.isBefore(until);

  static final _date = RegExp(
      r'(?:\d{4}年)?\d{1,2}月\d{1,2}[号日]|\d{4}-\d\d-\d\d|(?:上上|上|本|这)(?:周|星期)[一二三四五六日天]|大前天|前天|昨天|今天');
  // Use the same local civil dates and hour windows as their full forms.
  // Only the history parser sees the expansion, never the user's source text.
  static String _calendarText(String raw) => raw
      .replaceAll(RegExp('昨晚|昨夜'), '昨天晚上')
      .replaceAll('昨早', '昨天早上')
      .replaceAll('昨日', '昨天')
      .replaceAll('前晚', '前天晚上')
      .replaceAll('今早', '今天早上')
      .replaceAll('今晚', '今天晚上');
  static bool hasDate(String query) => _date.hasMatch(_calendarText(query));

  // Match a source phrase, not every occurrence of the word App. For
  // instance “昨天说的 App 名字” asks about an actual subject.
  static final appPlace = RegExp(
      r'(?:在|从)?\s*(?:普通聊天|主聊天|应用内|App\s*(?:聊天|(?=里|内|中)))'
      r'(?:记录)?\s*(?:里|内|中)?|(?:在|从)\s*App(?![a-z])',
      caseSensitive: false);

  static String _subject(String query) {
    final topic = query.replaceAll(_date, ' ')
        .replaceAll(appPlace, ' ')
        .replaceAll(RegExp('还记得|聊天记录|查一下|我们|咱们|哪些|什么|来着|一下|内容|原话|聊|说|提到|提过|谈|了|过|啥|吗|的|在|从|到|至|你|我'), ' ')
        .replaceAll(RegExp(r'[\s，。？！、,?!~～—]+'), ' ').trim();
    // “都聊了些什么” and “你跟我说了啥” are whole-window questions.
    // Do not erase 都/跟 inside a real subject such as 成都 or 跟团游.
    final residue = topic.replaceAll(' ', '');
    if (RegExp(r'^(?:都|些|有|跟|和|与|对|还|呢|呀|啊|分别|大概|主要|关于|话题)*$')
        .hasMatch(residue)) return '';
    return topic;
  }

  // The caller has already established the external archive. Parse only
  // the calendar phrase, without passing a QQ request as an App question.
  // An explicit invalid or ambiguous range must not become an unbounded read.
  static SpokenWindow? archiveRange(String raw, DateTime now) {
    final text = _calendarText(raw.replaceAll(RegExp(r'[「“『"][^」”』"\n]*[」”』"]'), ' '));
    final days = _date.allMatches(text).toList();
    if (days.isEmpty) return null;
    final empty = SpokenWindow(now, now, '');
    if (days.length > 2) return empty;
    final span = text.substring(days.first.start, days.last.end);
    if (days.length == 2 && !_bridge.hasMatch(
        text.substring(days.first.end, days.last.start))) return empty;
    final period = RegExp('^(?:凌晨|早上|早晨|上午|中午|下午|傍晚|晚上|夜里)')
        .firstMatch(text.substring(days.last.end).trimLeft())?[0] ?? '';
    return parse('$span${period}我们聊了什么？', now) ?? empty;
  }

  static final _bridge = RegExp(r'^\s*(?:到|至|~|～|—|-)\s*$');

  static SpokenWindow? parse(String query, DateTime now) {
    if (query.length > 160 || outside(query)) return null;
    query = _calendarText(query);
    final days = _date.allMatches(query).toList();
    // A short spoken question often has no written question mark.
    final asks = RegExp(r'(?:多少|几号|几点|哪里|哪儿|哪个|哪天|是谁|什么时候)\s*$')
        .hasMatch(query);
    DateTime? start = ConversationRecallPolicy.historyDay(
        asks ? '$query？' : query, now:now);
    DateTime? last = start;
    if (days.length == 2 && _bridge.hasMatch(
        query.substring(days.first.end, days.last.start)) &&
        RegExp('聊|说|原话|聊天记录|提过|谈过').hasMatch(query)) {
      DateTime? date(RegExpMatch m) => ConversationRecallPolicy.historyDay(
        '${m[0]}我们聊了什么？', now:now);
      start = date(days.first);
      last = date(days.last);
    }
    if (start == null || last == null || last.isBefore(start) ||
        last.difference(start).inHours > 24*14) return null;
    final hours = <String,(int,int)>{
      '凌晨':(0,6),'早上|早晨|上午':(5,12),'中午':(11,14),'下午':(12,18),
      '傍晚':(17,20),'晚上|夜里':(18,24)};
    var h = (0,24);
    // Restrict the clock only when the period modifies the speech itself.
    // In “昨天上午说的晚上聚餐” the evening belongs to the subject.
    query = query.replaceAll(appPlace, ' ');
    final speech = RegExp('说|聊|提过|提到|谈|原话').firstMatch(query);
    if (start == last && speech != null) {
      final before = query.substring(0, speech.start);
      for (final r in hours.entries) {
        final period = RegExp('(${r.key})'
            r'(?:[\s，,]|我们|咱们|我俩|你|我|和|跟|给|对|都|还|曾经|的)*$').firstMatch(before);
        if (period == null) continue;
        h = r.value;
        query = query.replaceRange(period.start, period.start + period[1]!.length, ' ');
        break;
      }
    }
    return SpokenWindow(DateTime(start.year,start.month,start.day,h.$1),
        DateTime(last.year,last.month,last.day,h.$2),_subject(query));
  }
  // Which records are allowed is decided by the real source and session.
  // A product name in an ordinary message must never disable original search.
  static bool outside(String s) => ConversationRecallPolicy.requestsExternalArchive(s);
}

/// Only explicit first-person plans can support a soft, same-day reference.
/// A deadline, reported speech or an uncertain prediction grants no action.
class MentionDate {
  static final _date = RegExp(
      r'大后天|后天|明天|今天|(?:下下|下|本|这)(?:周|星期)[一二三四五六日天]|(?:(\d{4})年)?(\d{1,2})月(\d{1,2})[号日]');
  static final _stop = RegExp('取消|改期|推迟|改到|不去|不用|不想|不再|不提|别提|别催|别提醒|别说|不要|办完|取了|拿了|收到了|已取|改天|延期|弄完|已经到了|已到|搞定|退了|退货|已还|完事');
  static String kind(String s) {
    if (RegExp('快递|包裹|驿站|取件|物流|送达|到货').hasMatch(s)) return 'parcel';
    if (RegExp('复诊|门诊|医院|体检|看牙|看病').hasMatch(s)) return 'visit';
    if (RegExp('面试|考试|答辩').hasMatch(s)) return 'exam';
    if (RegExp('约好|赴约|聚餐|见面').hasMatch(s)) return 'meet';
    return '';
  }
  static bool blocked(String text) => _stop.hasMatch(text);
  // A change that supplies a new unambiguous day supersedes the old day.
  static final _move=RegExp('改到|改成|推迟到|延期到|改期到');
  static final _allReminders = RegExp(
    r'^(?:(?:以后|接下来|今天)?(?:所有|任何|全部|什么)(?:事|事项)?(?:都)?|今天都)'
    r'(?:不用|不要|别)(?:再)?提醒(?:我)?[啦了。！! ]*$');
  static final _quiet = RegExp(r'(?:别|不用|不要)(?:再)?(?:提醒|催|提起)|别提|不提了');
  static final _change = RegExp(r'取消|不用去|不去了|改期|改到|改成|推迟|延期');
  static final _result = RegExp(r'搞定了|已经取|已经拿|已经办|已取|收到了|取完|取了|拿到了|拿完了|办完了|退货|已退');

  // Only determines whether an earlier reminder candidate may still surface.
  // A request for quiet is independent of the outcome, even in a negative
  // statement. Neither signal writes back a completion or removes history.
  static Iterable<({String subject, bool todayOnly})> _updates(String text) sync* {
    if (!_quiet.hasMatch(text) && !_change.hasMatch(text) && !_result.hasMatch(text)) return;
    for (final sentence in text.split(RegExp(r'[。！!；;\n]'))) {
      final parts = sentence.split(RegExp('[，,]'));
      for (var i = 0; i < parts.length; i++) {
        final part = parts[i].trim();
        if (part.isEmpty || MemoryLifecyclePolicy.nonAssertion(part)) continue;
        final quiet = _quiet.hasMatch(part);
        if (!quiet) {
          if (RegExp('没(?:有)?(?:收到|取|拿|办完|取消)|还没|没有改期|没有延期').hasMatch(part)) continue;
          if (_change.hasMatch(part)) {
            if (MemoryLifecyclePolicy.signal(part) == LifecycleSignal.uncertain) continue;
          } else if (!_result.hasMatch(part) || MemoryLifecyclePolicy.blocksInferredClosure(part)) {
            continue;
          }
        }
        // An elliptical reply in the same sentence may refer to the subject
        // just named. Never borrow a subject from a different message.
        var subject = part;
        if (i > 0 && kind(part).isEmpty && _subject(part).isEmpty) {
          subject = parts[i-1].trim();
          if (MemoryLifecyclePolicy.nonAssertion(subject)) continue;
        }
        yield (subject: subject, todayOnly: quiet && part.contains('今天'));
      }
    }
  }

  static bool closesPrior(String text) =>
      _allReminders.hasMatch(text.trim()) || _updates(text).isNotEmpty;
  static bool eligible(String query) =>
      !RegExp('别(?:再)?(?:催|提醒|提起)|不(?:用|要)(?:再)?(?:提醒|催|提)|不想听').hasMatch(query) &&
      RegExp('下班|到家|回家|忙完|今天.{0,5}(有事|什么事|安排|要做)|还有什么|忘了什么|还有啥').hasMatch(query);

  // Remove generic timing, delivery and status words before comparing subjects.
  // The remaining tokens are ephemeral: no new text is added to the cache.
  static Set<String> _subject(String s) {
    final words=s.toLowerCase().replaceAll(_date,' ').replaceAll(_quiet,' ').replaceAll(RegExp(
      r'我的|这个|那个|这件|那件|这份|那份|这次|那次|刚刚|已经|刚才|上午|下午|早上|晚上|之前|以后|后面|'
      r'快递|包裹|驿站|取件|物流|送达|到货|下单|寄出|送到|取到|取回|到了|'
      r'取消|改期|改到|改成|延期|推迟|别提|不要|不用|提醒|不用再|不去了|已取|取完|取了|拿了|拿到|收到|办完|搞定|'
      r'我|你|了|的|把|在|要|到|给|是|还|去|会|得|就|先|又|有|已|那|这'), ' ');
    final keys=<String>{};
    for(final m in RegExp(r'[a-z0-9]+|[\u3400-\u9fff]{2,}').allMatches(words)){
      final v=m[0]!;
      if(v.codeUnitAt(0)<0x3400){keys.add(v);continue;}
      for(int i=1;i<v.length;i++) keys.add(v.substring(i-1,i+1));
    }
    return keys;
  }

  /// Chronological, user-only records. A later message can replace one
  /// identifiable plan, never all plans of a class or the rest of history.
  static List<int> openToday(List<({String text,DateTime at})> records,DateTime now){
    final dueByIndex=<int,int>{};
    final tags=<int,Set<String>>{};
    final kinds=<int,String>{};
    for(int i=0;i<records.length;i++){
      final r=records[i];
      if(_allReminders.hasMatch(r.text.trim())){
        if(r.text.trimLeft().startsWith('今天')){
          final day = key(r.at.toLocal());
          dueByIndex.removeWhere((_, due) => due == day);
        } else {
          dueByIndex.clear();
        }
        continue;
      }
      for (final update in _updates(r.text)) {
        final category = kind(update.subject);
        final tag = _subject(update.subject);
        if (category.isEmpty && tag.isEmpty) continue;
        final earlier = dueByIndex.keys.where((j) =>
            (!update.todayOnly || dueByIndex[j] == key(r.at.toLocal())) &&
            (category.isEmpty || kinds[j] == category)).toList();
        final matched = earlier.where((j) => tags[j]!.intersection(tag).isNotEmpty).toList();
        // "红色水杯" and "蓝色水杯" both match 水杯. Keep both unless
        // the update identifies just one. A missing category needs a name.
        if (matched.length > 1) {
          final specific = matched.where((j) => tag.any((token) => tags[j]!.contains(token) &&
              !matched.any((k) => k != j && tags[k]!.contains(token)))).toList();
          if (specific.length == 1) dueByIndex.remove(specific.single);
        } else if (matched.length == 1) {
          dueByIndex.remove(matched.single);
        } else if (category.isNotEmpty && earlier.length == 1 && tag.isEmpty) {
          dueByIndex.remove(earlier.single);
        }
      }
      final planned=due(r.text,r.at);
      if(planned!=null){
        kinds[i]=kind(r.text);
        tags[i]=_subject(r.text);
        dueByIndex[i]=key(planned);
      }
    }
    return dueByIndex.keys.where((j)=>dueByIndex[j]==key(now)).toList();
  }
  static int key(DateTime d) => d.year * 10000 + d.month * 100 + d.day;
  static DateTime? due(String user, DateTime said) {
    if (user.length>320 || kind(user).isEmpty || blocked(user.replaceAll(_move,'')) ||
        RegExp('大概|也许|可能|打算|应该|好像|如果|月底|之前|截止|[?？“”「」]|他说|她说|说我|转发|假如|不确定|[号日天]前').hasMatch(user)) return null;
    final moves=_move.allMatches(user).toList();
    if(moves.length>1) return null;
    final days = _date.allMatches(moves.isEmpty?user:user.substring(moves.single.end)).toList();
    if (days.length != 1 || !RegExp('到|取|去|约|要|有|来|参加|安排|送|拿|改成').hasMatch(user)) return null;
    if(RegExp('不用管|别再|已经拿|拿到了|已收到|没有约|不打算|没打算|并非|不需要|没安排|取消了').hasMatch(user)) return null;
    final d=days.single, s=d[0]!;
    final anchor=said.toLocal();
    DateTime day(int n)=>DateTime(anchor.year,anchor.month,anchor.day+n);
    final n=const {'今天':0,'明天':1,'后天':2,'大后天':3}[s];
    if(n!=null) return day(n);
    if(d[2]!=null){
      final y=int.tryParse(d[1]??'');
      final month=int.parse(d[2]!), date=int.parse(d[3]!);
      var result=DateTime(y??anchor.year,month,date);
      if(y==null && result.isBefore(day(0))) result=DateTime(anchor.year+1,month,date);
      if(result.month!=month || result.day!=date || result.isBefore(day(0)) ||
          result.difference(day(0)).inDays>120) return null;
      return result;
    }
    final week = s.startsWith('下下')?14:s.startsWith('下')?7:0;
    final target='一二三四五六日'.indexOf(s[s.length-1].replaceAll('天','日'))+1;
    final result=day(week+target-anchor.weekday);
    return result.isBefore(day(0))?null:result;
  }
}

/// Compact term frequencies. The cache holds hashed terms and counts, never a
/// transcript. Re-read the real messages before displaying any excerpt.
class OriginalTerms {
  static final _pieces=RegExp(r'[\u3400-\u9fff]+|[a-z0-9]+');
  static int hash(String s) {
    var h=5381;
    for(final r in s.codeUnits){h=(h*33+r)&0x7fffffff;}
    return h;
  }
  static Map<int,int> of(String value) {
    final out=<int,int>{};
    void add(String s){final h=hash(s);out[h]=(out[h]??0)+1;}
    for(final m in _pieces.allMatches(value.toLowerCase())){
      final s=m[0]!;
      if(s.codeUnitAt(0)<0x3400){add(s);continue;}
      for(var i=0;i<s.length;i++){
        add(s[i]);
        if(i>0) add(s.substring(i-1,i+1));
      }
    }
    return out;
  }

  static List<double> bm25(List<Map<int,int>> docs, String query,{List<int>? fullSizes}) {
    final wanted=of(query).keys;
    if(docs.isEmpty || wanted.isEmpty) return List.filled(docs.length,0.0);
    final df=<int,int>{};
    final sizes=<int>[];
    var total=0;
    for(final doc in docs){
      final size=fullSizes?[sizes.length]??doc.values.fold<int>(0,(a,b)=>a+b);
      sizes.add(size);total+=size;
      for(final k in wanted){
        if(doc.containsKey(k)) df[k]=(df[k]??0)+1;
      }
    }
    final avg=math.max(1.0,total/docs.length);
    final idf={for(final e in df.entries) e.key:math.log((docs.length+1)/(e.value+0.5))};
    return List.generate(docs.length,(i){
      var sum=0.0;
      final k=1.5*(0.25+0.75*sizes[i]/avg);
      for(final term in wanted){
        final count=docs[i][term];
        if(count!=null) sum+=idf[term]!*count*2.5/(count+k);
      }
      return sum;
    });
  }

  static final _correction = RegExp(
    '说错了|写错了|记错了|纠正一下|更正|改成|改为|不是.{1,18}[，, ]+是');
  static bool isCorrection(String text) => _correction.hasMatch(text);

  static int actionAlignment(String query,String text){
    final repayment=RegExp('还钱|还款|借款|借.{0,6}[钱元块百千]|垫付|还我|还他|还她|欠款|[日前底]还|前还').hasMatch(text);
    final meeting=RegExp('吃饭|请客|请吃|请.{0,4}饭|聚餐|答谢饭').hasMatch(text);
    if(RegExp('还钱|还款|借款|欠款|还我钱|催款').hasMatch(query)) return repayment?3:0;
    if(RegExp('吃饭|请客|饭局|聚餐').hasMatch(query)) return meeting?3:0;
    if(RegExp('催|拖着|兑现|到期').hasMatch(query) && repayment &&
       RegExp('前还|到期|还款|约定|[月日号周底].{0,6}还').hasMatch(text)) return 1;
    return 0;
  }

  static bool specificOverlap(String query,String text){
    final pieces=RegExp(r'[a-zA-Z0-9]{2,}|[\u3400-\u9fff]{2,}').allMatches(query);
    for(final piece in pieces){
      final s=piece[0]!;
      for(int i=0;i+1<s.length;i++){
        final key=s.substring(i,i+2);
        if(!const {'什么','怎么','这个','那个','的是','的事','还是','是不','是的','多少','你说','今天','明天','昨天','我说','一下','记得','之前','我们','还有','她说','他说','好像','其实','不是','一下子','就是','现在'}.contains(key) &&
            text.contains(key)) return true;
      }
    }
    return false;
  }

  static double cosine(List<double> a,List<double> b) {
    if(a.length!=b.length || a.isEmpty) return -1;
    double ab=0,aa=0,bb=0;
    for(int i=0;i<a.length;i++){ab+=a[i]*b[i];aa+=a[i]*a[i];bb+=b[i]*b[i];}
    return aa>0 && bb>0 ? ab/math.sqrt(aa*bb) : -1;
  }

  static String clip(String text,int size, {String query=''}) {
    if (size <= 0) return '';
    if(text.length<=size) return text;
    final chars=text.runes.toList();
    if(chars.length<=size) return text;
    if (size == 1) return String.fromCharCode(chars.first);
    var start=0, best=0;
    final terms=of(query);
    if(terms.isNotEmpty){
      final change = size >= 24 ? _correction.allMatches(text).lastOrNull : null;
      // Only use a correction as an excerpt anchor. It does not say which
      // value is valid. Keep its context and the topic in source order.
      final width = change == null ? size : (size - 3) ~/ 3;
      for(var i=0;i<chars.length;i+=width~/2){
        final section=String.fromCharCodes(chars,i,math.min(i+width,chars.length));
        final score=of(section).keys.where(terms.containsKey).length;
        if(score>best){best=score;start=i;}
      }
      if (change != null && best > 0) {
        final at = text.substring(0,change.start).runes.length;
        final length = size - width - 3;
        final from = (at - length ~/ 3).clamp(0,chars.length-length).toInt();
        final end = math.min(start+width,chars.length);
        final first = math.min(start,from), last = math.max(end,from+length);
        if (last-first <= size-2) {
          final offset = math.min(first, chars.length - (size-2));
          return (offset == 0 ? '' : '…') +
              String.fromCharCodes(chars,offset,offset+size-2) +
              (offset+size-2 == chars.length ? '' : '…');
        }
        return (first == 0 ? '' : '…') +
            String.fromCharCodes(chars,first,math.min(from+length,end)) + '…' +
            String.fromCharCodes(chars,math.max(start,from),last) +
            (last == chars.length ? '' : '…');
      }
    }
    return '${start>0?"…":""}${String.fromCharCodes(chars.skip(start).take(size))}${start+size<chars.length?"…":""}';
  }
}
