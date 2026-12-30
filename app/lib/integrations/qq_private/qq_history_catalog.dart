import 'package:sqflite/sqflite.dart';
import '../../core/memory/original_policy.dart';
import '../../core/agent/read_instruction.dart';
import 'qq_display_names.dart';

/// Read-only directory shared by App retrieval and the owner's QQ adapter.
/// Names are search labels, never identity or disclosure authority.
class QqHistoryCatalog {
  QqHistoryCatalog(this.sql);
  final DatabaseExecutor sql;
  Future<List<Map<String,Object?>>> list({String? scope,String kind='all',int resetAt=0,int? until,int? through}) async {
    final rows=await sql.rawQuery('SELECT c.*,COUNT(a.seq) AS message_count,'
      'MIN(a.observed_at) AS first_at,MAX(a.observed_at) AS last_at '
      'FROM qq_conversations c LEFT JOIN qq_archive a ON a.conversation_id=c.id '
      'AND a.observed_at>=? ${until==null?'':'AND a.observed_at<?'} ${through==null?'':'AND a.seq<=?'} '
      'WHERE 1=1 ${scope==null?'':'AND c.scope=?'} ${kind=='all'?'':'AND c.kind=?'} '
      'GROUP BY c.id ORDER BY MAX(a.seq) DESC,c.id LIMIT 200',
      [resetAt,if(until!=null)until,if(through!=null)through,if(scope!=null)scope,if(kind!='all')kind]);
    final names=<String,QqDisplayNames>{};final result=<Map<String,Object?>>[];
    for(final row in rows) {
      final source=row['scope'] as String;
      final labels=names[source]??=await QqDisplayNames.read(sql,source);
      final group=row['kind']=='group';final label=group?labels.groups[row['target']]:null;
      result.add({...row,'name':group?label??'未命名群聊':'本人QQ私聊','named':label!=null});
    }
    return result;
  }
  static final _switch = RegExp(r'(?:^|[，,。；;\n])\s*(?:请|还是|再)?(?:改查|改看|换成|换到|切换到|换查|换看)');
  static String _targetClause(String query) {
    final change = _switch.allMatches(query).lastOrNull;
    return change == null ? query : query.substring(change.start);
  }

  static SpokenWindow? windowFor(String query, DateTime now) {
    final clause=_targetClause(query);
    return SpokenWindow.archiveRange(SpokenWindow.hasDate(clause)?clause:query,now);
  }

  // A clearly delimited target is an identity hint. Do not substring-match
  // a known shorter name inside an unknown name, or treat a search topic
  // ("群里有人提到「蓝鲸群」吗") as the requested conversation.
  static final _quotedGroup = RegExp(
    r'[「“『"]([^」”』"\n]{1,80})[」”』"]\s*(?=(?:这个|那个|里?的)?群|里的(?:聊天记录|消息|记录))');
  static const _command =
    r'(?:你能不能|你能|你可以|我想|请你|请|帮我|能不能|可以|还是|再|麻烦你)?'
    r'(?:查看|看看?|查查?|翻翻?|搜搜?|检索|核对|读取?|调取|换成|换到|切换到|改查|改看|换查|换看)(?:到了?|一下|下)?\s*';
  static final _directGroup = RegExp(
    r'(?:^|[，,。；;\n])\s*' + _command +
    r'[「“『"]?([^\s，。！？；,;「“『"」”』]{1,60}?群)[」”』"]?'
    r'(?=的群|的(?:聊天记录|消息|记录)|这个群|那个群|里|内|昨天|今天|最近|刚才|[，。？！? ]|$)');
  // “昨天蓝鲸群里说了什么” also specifies a target. Strip time before
  // matching, so “昨天群里” does not become a group named “昨天群”.
  static final _bareGroup = RegExp(
    r'(?:^|[，,。；;\n])\s*([^\s，。！？；,;「“『"」”』]{1,60}?群)'
    r'(?=里|内|的(?:消息|聊天记录|记录)|昨天|今天|昨晚|最近|说了|聊了)');
  static const _day =
    r'(?:(?:\d{4}年)?\d{1,2}月\d{1,2}[号日]|\d{4}-\d\d-\d\d|(?:上上|上|本|这)(?:周|星期)[一二三四五六日天]|'
    r'大前天|前天|昨天|昨日|今天|昨晚|昨夜|昨早|前晚|今早|今晚|刚才|最近|之前|现在)';
  static final _beforeGroup = RegExp(
    r'^(?:请问|你们?|我们?)?(?:' + _command + ')?(?:' + _day + r'(?:(?:到|至|~|～|—|-)' + _day + r')?'
    r'(?:上午|下午|凌晨|早上|早晨|中午|傍晚|晚上|夜里)?的?)?(?:在|从)?\s*');
  static final _genericGroup = RegExp(
    r'^(?:在|QQ?|这[个些]?|那[个些]?|哪[个些]?|几个|一个|每个|各个?|全部|所有|不同|其他|其它|另外一个|另一个|别的)群$',
    caseSensitive:false);
  static final _topic = RegExp(r'群里|群内|提到|说过|聊过|QQ私聊|群聊|的消息|发了|发的|讨论',caseSensitive:false);
  static String? _explicitGroup(String text) {
    if (!text.contains('群')) return null;
    final compact=text.replaceAll(RegExp(r'[ \t]+'),'');
    final direct = (_directGroup.firstMatch(compact)?[1] ?? _bareGroup.firstMatch(compact)?[1])
        ?.replaceFirst(_beforeGroup, '');
    if (direct != null && direct != '群' && !_genericGroup.hasMatch(direct) &&
        !_topic.hasMatch(direct.substring(0,direct.length-1))) return direct;
    final quoted = _quotedGroup.firstMatch(text);
    if (quoted == null || _topic.hasMatch(text.substring(0,quoted.start))) return null;
    final name = quoted[1]!.trim();
    return name.isEmpty ? null : name;
  }
  static List<Map<String,Object?>> namedMatches(String query,List<Map<String,Object?>> rows) {
    final text=_targetClause(query).toLowerCase();
    final target=_explicitGroup(text);
    final hits=rows.where((r)=>r['kind']=='group' && r['named']==true &&
      (target == null ? text.contains((r['name'] as String).toLowerCase())
          : target == (r['name'] as String).toLowerCase())).toList();
    if(hits.isEmpty && target!=null && target.endsWith('群')) {
      // A literal directory name (including its final 群) wins. Only then
      // accept a spoken suffix for a label saved without it.
      final label=target.substring(0,target.length-1).trimRight();
      return rows.where((r)=>r['kind']=='group' && r['named']==true &&
          label==(r['name'] as String).toLowerCase()).toList();
    }
    if(hits.length<2) return hits;
    // An overlapping short name is not a second requested group. Identical
    // names remain ambiguous and must be resolved using the directory.
    return hits.where((r)=>!hits.any((other)=>other['id']!=r['id'] &&
      (other['name'] as String).length>(r['name'] as String).length &&
      (other['name'] as String).toLowerCase().contains((r['name'] as String).toLowerCase()))).toList();
  }
  static String kindFor(String query) {
    query=_targetClause(query);
    if(RegExp(r'QQ\s*(私聊|单聊)|私聊记录',caseSensitive:false).hasMatch(query)) return 'private';
    if(_explicitGroup(query)!=null) return 'group';
    if(RegExp(r'Q群|群聊|群友|群里|群内|在群|群消息|群记录|这个群|那个群|群的.{0,12}(消息|记录)',caseSensitive:false).hasMatch(query)) return 'group';
    return 'all';
  }
  static bool namedReference(String query) {
    final clause=_targetClause(query);
    return _explicitGroup(clause)!=null || RegExp(r'这个群|那个群|名为|叫.{1,80}的群').hasMatch(clause);
  }

  // Apply the same source boundary to routing metadata, automatic recall
  // and tool reads. A denied lookup must end before opening the directory.
  static RegExpMatch? _denial(String text) =>
      ReadInstruction.decline.firstMatch(text) ?? ReadInstruction.deniedRead(text);

  static bool restricted(String raw) => _scope(raw).restricted;
  static String ownerCue(String raw) => _scope(raw).cue;

  Future<List<Map<String,Object?>>> listForTurn(String raw, {int resetAt = 0}) async {
    final scope = _scope(raw);
    if (!scope.restricted) return list(resetAt: resetAt);
    final cue = scope.cue;
    if (cue.isEmpty) return const [];
    final kind = kindFor(cue);
    if (kind == 'private') return list(kind: kind, resetAt: resetAt);
    if (kind != 'group') return const [];
    return namedMatches(cue, await list(kind: kind, resetAt: resetAt));
  }

  // Resolve the owner's words before accepting any model query or cursor.
  static ({String cue, bool restricted}) _scope(String raw) {
    final instruction = ReadInstruction(raw);
    if (instruction.noTools) return (cue: '', restricted: true);
    final text = instruction.text;
    if (text != raw.trim() && !RegExp(r'查|看|翻|找|搜|检索|核对|读|消息|记录|说了|聊了|什么|谁').hasMatch(text)) {
      return (cue: '', restricted: _denial(text) != null);
    }
    final normalized = text.replaceAll(RegExp(r'(?:只|仅)(?=查|看|翻|搜|检索|核对|读)'), '');
    if (_denial(normalized) == null) return (cue: normalized, restricted: false);
    final kept = <String>[];
    var restricted = false;
    for (final clause in normalized.split(ReadInstruction.split)) {
      final denial = _denial(clause);
      if (denial == null) {
        kept.add(clause);
        continue;
      }
      final object = clause.substring(denial.end);
      // An independent App or room restriction cannot cancel the owner's
      // QQ lookup. A bare refusal, however, still stops the active lookup.
      if (!ReadInstruction.stopsLookup(clause) &&
          !RegExp(r'群|私聊|QQ', caseSensitive: false).hasMatch(clause)) {
        final limits = ReadInstruction(clause);
        if (limits.noMemory || limits.noRoom || limits.noWeb ||
            RegExp(r'系统|工作区|报告-|天气').hasMatch(object)) continue;
      }
      restricted = true;
      final denied = _explicitGroup('查$object')?.toLowerCase();
      final allowed = _explicitGroup(_targetClause(kept.join('，')))?.toLowerCase();
      // Before resolving directory IDs, either label may have the spoken
      // suffix accepted by namedMatches. Only retain a distinct group.
      if (denied != null && allowed != null && denied != allowed &&
          denied != '${allowed}群' && allowed != '${denied}群') continue;
      kept.clear();
    }
    final cue = kept.join('，').trim();
    // After a refusal, merely mentioning another group is not a new grant.
    final allowed = !restricted || kept.any((part) =>
        RegExp('^' + _command).hasMatch(part.trimLeft()) &&
        (_explicitGroup(part) != null || kindFor(part) == 'private'));
    return (cue: allowed ? cue : '', restricted: restricted);
  }

  static bool request(String query) {
    final text=ownerCue(query);
    if(RegExp(r'^(?:请|先|你)?(?:不要|不用|别|无需)|^(?:如果|假如|假设|比如|[>“「"])').hasMatch(text)) return false;
    if(RegExp(r'开发|实现|设计|新增功能|修改代码|接口怎么|怎么接入|如何接入').hasMatch(text)) return false;
    return (kindFor(text)!='all' || RegExp(r'QQ.{0,10}(历史|记录|说过|聊过)',caseSensitive:false).hasMatch(text)) &&
      (RegExp(r'看|查|读|找|翻|检索|核对|记得|记录|内容|说了|聊了|说过|聊过|哪些群|什么群|群列表').hasMatch(text) ||
       _switch.hasMatch(text));
  }
  static Map<String,Object?> entry(Map<String,Object?> row)=>{
    'conversation_id':row['id'],'name':row['name'],'kind':row['kind'],
    'message_count':row['message_count'],'first_at':row['first_at'],'last_at':row['last_at']};
}
