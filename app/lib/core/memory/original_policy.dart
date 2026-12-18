import 'dart:math' as math;

import 'conversation_recall_policy.dart';

/// Stateless rules. Calendar days are local civil dates, not 24-hour offsets.
class SpokenWindow {
  const SpokenWindow(this.from, this.until, this.topic);
  final DateTime from, until;
  final String topic;
  bool contains(DateTime value) => !value.isBefore(from) && value.isBefore(until);

  static final _date = RegExp(
      r'(?:\d{4}年)?\d{1,2}月\d{1,2}[号日]|\d{4}-\d\d-\d\d|(?:上上|上|本|这)(?:周|星期)[一二三四五六日天]|大前天|前天|昨天|今天');
  static SpokenWindow? parse(String query, DateTime now) {
    if (query.length > 160 || outside(query)) return null;
    final days = _date.allMatches(query).toList();
    DateTime? start = ConversationRecallPolicy.historyDay(query, now:now);
    DateTime? last = start;
    if (days.length == 2 && RegExp(r'^\s*(?:到|至|~|～|—|-)\s*$').hasMatch(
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
    if (start == last) {
      for (final r in hours.entries) {
        if (RegExp(r.key).hasMatch(query)) h = r.value;
      }
    }
    final subject = query.replaceAll(_date, ' ').replaceAll(RegExp(hours.keys.join('|')), ' ')
        .replaceAll(RegExp('还记得|聊天记录|查一下|我们|咱们|哪些|什么|来着|一下|内容|原话|聊|说|提到|提过|谈|了|过|啥|吗|的|在|从|到|至|你|我'), ' ');
    return SpokenWindow(DateTime(start.year,start.month,start.day,h.$1),
        DateTime(last.year,last.month,last.day,h.$2),subject.trim());
  }
  static bool outside(String s) =>
      RegExp('QQ|群聊|模型对谈|沉浸房间|角色扮演|作品内',caseSensitive:false).hasMatch(s);
}

/// Only explicit first-person plans can support a soft, same-day reference.
/// A deadline, reported speech or an uncertain prediction grants no action.
class MentionDate {
  static final _date = RegExp(
      r'大后天|后天|明天|今天|(?:下下|下|本|这)(?:周|星期)[一二三四五六日天]|(?:(\d{4})年)?(\d{1,2})月(\d{1,2})[号日]');
  static final _stop = RegExp('取消|改期|推迟|改到|不去|不用|不想|不再|不提|别提|别催|别提醒|别说|不要|已经|办完|取了|拿了|收到了|已取|改天|延期|弄完|已到|搞定|退了|退货|已还|完事');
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
  static bool closesPrior(String text)=>RegExp(
      '取消|别催|别提醒|别提|不用提醒|不用再|不用去|不去了|改期|改到|推迟|延期|搞定了|已经取|已经拿|已经办|已取|收到了|取完|取了|不提了').hasMatch(text);
  static bool eligible(String query) => !blocked(query) &&
      RegExp('下班|到家|回家|忙完|今天.{0,5}(有事|什么事|安排|要做)|还有什么|忘了什么|还有啥').hasMatch(query);
  static int key(DateTime d) => d.year * 10000 + d.month * 100 + d.day;
  static DateTime? due(String user, DateTime said) {
    if (user.length>320 || kind(user).isEmpty || blocked(user.replaceAll(_move,'')) ||
        RegExp('大概|也许|可能|打算|应该|好像|如果|月底|之前|截止|[?？“”「」]|他说|她说|说我|转发|假如|不确定|[号日天]前').hasMatch(user)) return null;
    final moves=_move.allMatches(user).toList();
    if(moves.length>1) return null;
    final days = _date.allMatches(moves.isEmpty?user:user.substring(moves.single.end)).toList();
    if (days.length != 1 || !RegExp('到|取|去|约|要|有|来|参加|安排|送|拿|改成').hasMatch(user)) return null;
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

  static bool isCorrection(String text)=>RegExp(
    '说错了|写错了|记错了|纠正一下|更正|改成|改为|不是.{1,18}[，, ]+是').hasMatch(text);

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
    if(text.length<=size) return text;
    final chars=text.runes.toList();
    if(chars.length<=size) return text;
    var start=0, best=0;
    final terms=of(query);
    if(terms.isNotEmpty){
      for(var i=0;i<chars.length;i+=size~/2){
        final section=String.fromCharCodes(chars.skip(i).take(size));
        final score=of(section).keys.where(terms.containsKey).length;
        if(score>best){best=score;start=i;}
      }
    }
    return '${start>0?"…":""}${String.fromCharCodes(chars.skip(start).take(size))}${start+size<chars.length?"…":""}';
  }
}
