import '../models/chat_message.dart';
import 'dart:convert';
import 'package:sqflite/sqflite.dart';
import '../../integrations/qq_private/qq_archive_reader.dart';
import '../../integrations/qq_private/qq_history_catalog.dart';
import 'brain_work_fence.dart';
import 'conversation_source_store.dart';

/// Small source contract passed from retrieval to the winning App commit.
/// QQ-derived expression is distinguishable from new App growth evidence.
class QqContextEvidence {
  const QqContextEvidence(this.stamps,this.fence,{this.additionalFences=const []});
  final List<Map<String,Object?>> stamps;
  final BrainWorkFence fence;
  final List<BrainWorkFence> additionalFences;
  static Future<QqContextEvidence> capture(DatabaseExecutor sql,List<Map<String,Object?>> stamps) async {
    final identity={for(final key in ['state_lineage_id','state_generation','runtime_state_epoch_v1',
      'conversation_context_reset_at','conversation_context_reset_count'])key:await BrainWorkFence.value(sql,key)};
    return QqContextEvidence(List.unmodifiable(stamps),BrainWorkFence(identity:identity));
  }
  static QqContextEvidence? merge(Iterable<QqContextEvidence?> values) {
    final sources=values.whereType<QqContextEvidence>().toList();if(sources.isEmpty) return null;
    final unique=<String,Map<String,Object?>>{};
    for(final source in sources) {for(final stamp in source.stamps) {unique[jsonEncode(stamp)]=stamp;}}
    return QqContextEvidence(unique.values.toList(),sources.first.fence,
      additionalFences:[for(final source in sources)...[source.fence,...source.additionalFences]]);
  }
  // App chat and the QQ client have different defaults. The client already
  // has an explicit conversation scope. App chat needs a user-owned cue.
  static bool archiveRequest(String raw) {
    final q = QqHistoryCatalog.ownerCue(raw);
    if (q.isEmpty || _decline.hasMatch(q) || _narration(q)) return false;
    if (!_channel.hasMatch(q) && RegExp('qq(音乐|飞车|浏览器|邮箱|空间|输入法)',caseSensitive:false).hasMatch(q)) return false;
    return _archiveShortcut.hasMatch(q) || QqHistoryCatalog.request(q) ||
        (_channel.hasMatch(q) && _ask.hasMatch(q));
  }

  // A channel followed by a bare search term is a lookup too. Keep the
  // ordinary evidence path so withdrawal can still cancel a pending reply.
  static final _archiveShortcut = RegExp(
    r'^(?:群里|群内|群聊|群消息|群记录|QQ?群|私聊记录)\s*[:：]?\s*'
    r'(?:呢|咋样|有什么|(?:的)?(?!我|他|她|有人|大家|今天|昨天|刚刚|刚才|发了|来了|真的|好像|都在|正在|又在|有个|有一|有只)'
    r'([\u3400-\u9fffA-Za-z0-9_·]{2,16})(?<![了啦呀吧啊哦]))[？? ]*$',
    caseSensitive: false,
  );

  static final _external = RegExp(
    r'(?:群友|群里|群内|私聊|网友|别人|群成员)(?:在群里)?'
    r'(?:[^\s，。！？；,;“”「」‘’"：:\n\uFFFC]{1,24}?\s*)?'
    r'(?:发来|说[：:了过]?|转发|发的|提到|[：:])|(?:群聊|群记录|聊天记录)[：:]');
  static final _own = RegExp(
    r'^(?:但(?:是)?|而|不过|其实|至于|更正[一下]*[：:]?)?\s*'
    r'((?:我(?!们)|帮我|请帮我|提醒我|明天提醒我).+)');
  static final _backToOwner = RegExp(
    r'^(?:(?:而|至于)\s*我(?!们)|(?:但(?:是)?|不过)\s*我(?:自己|本人|这边|的话|倒是)|'
    r'我(?:自己|本人|这边)?\s*[：:]|我(?:本人|这边|自己则|自己倒是))');
  static final _breaks = RegExp(r'[，。；,;\n！？!?]');
  // A closed, attributed quotation ends a turn even when the punctuation
  // was inside it. A quoted title in an unquoted transcript does not.
  static final _closedReport = RegExp('(?:${_external.pattern})\\s*\uFFFC');
  static String personalText(String raw) {
    if (!_external.hasMatch(raw) && !archiveRequest(raw)) return raw;
    // Keep the original chat intact. Only independent owner clauses are
    // usable by growth, pending-task and personality evidence checks.
    if (raw.contains('\uFFFC')) return ''; // Never trust an input placeholder.
    final plain=raw.replaceAll(RegExp(r'“[^”]*”|「[^」]*」|‘[^’]*’|"[^"]*"|『[^』]*』' r"|'[^']*'"), '\uFFFC');
    if(RegExp(r'[“”「」‘’"『』]' r"|'").hasMatch(plain)) return '';
    final own = <String>[];
    var reporting = false;
    var awaitingQuote = false;
    final turns = plain.replaceAllMapped(_closedReport, (match) => '${match[0]}\n');
    for (final part in turns.split(_breaks)) {
      final clause = part.trim();
      if (clause.isEmpty) continue;
      final speaker = _external.firstMatch(clause);
      if (speaker != null) {
        // Closing a delimited quote ends the speaker's turn. A comma or
        // newline inside an unquoted transcript does not change the speaker.
        final tail = clause.substring(speaker.end).trim();
        awaitingQuote = tail.isEmpty;
        reporting = !tail.startsWith('\uFFFC');
        continue;
      }
      if (awaitingQuote && clause.startsWith('\uFFFC')) reporting = false;
      awaitingQuote = false;
      if (reporting && !_backToOwner.hasMatch(clause)) continue;
      reporting = false;
      final text = _own.firstMatch(clause)?[1]?.trim();
      if (text != null && !text.contains('\uFFFC') &&
          !_channel.hasMatch(text) && !archiveRequest(text)) {
        own.add(text);
      }
    }
    return own.join('。');
  }

  static ConversationSourceMaterial projected(ConversationSourceMaterial raw) {
    final m=raw.message;
    if(!m.isUser) return raw;
    final text=personalText(m.content);
    if(text==m.content) return raw;
    // Authorization and edits still refer to the unmodified source stamp.
    return ConversationSourceMaterial(source:raw.source,personalExcerpt:true,message:ChatMessage(
        id:m.id,role:m.role,content:text,createdAt:m.createdAt));
  }

  static bool independentOriginal(String content) =>
      personalText(content).trim().isNotEmpty &&
      !RegExp(r'^(?:转发|引用|聊天记录|[>「“])|(?:他|她)(?:在群里)?(?:发来|说[：:了过]?|转发|发的)')
          .hasMatch(content.trim());

  // Midnight or an exclusion can split a pair. For a missing assistant
  // check only receipt metadata, without reading out-of-window chat text.
  static Future<Set<String>> externalQuotes(DatabaseExecutor sql,
      Iterable<ConversationSourceMaterial> materials) async {
    final missing = <String,String>{};
    final present = {for (final m in materials) m.message.id: m.source};
    final blocked = <String>{};
    for (final m in materials) {
      final peer = m.source.assistantMessageId;
      if (!m.message.isUser || peer == null || !m.source.mayGrow) continue;
      final other = present[peer];
      if (other != null && other.reason != 'qq_reference_assistant') continue;
      if (independentOriginal(m.message.content)) continue;
      if (other == null) {
        missing[peer] = m.message.id;
      } else {
        blocked.add(m.message.id);
      }
    }
    if (missing.isEmpty || (await sql.rawQuery(
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name='qq_receipts' LIMIT 1")).isEmpty) {
      return blocked;
    }
    final ids = missing.keys.toList();
    for (int i = 0; i < ids.length; i += 200) {
      final page = ids.skip(i).take(200).toList();
      final rows = await sql.rawQuery(
          'SELECT m.id FROM messages m JOIN qq_receipts q ON q.message_id=m.id '
          'AND q.message_revision=COALESCE(m.source_revision,0) '
          "WHERE m.role='assistant' AND m.id IN (${List.filled(page.length,'?').join(',')})", page);
      for (final row in rows) {
        blocked.add(missing[row['id']]!);
      }
    }
    return blocked;
  }

  // Mentioning something seen in a group does not request its archive.
  static bool _narration(String text) =>
      RegExp(r'^我[^，。！？\n]{0,12}(?:在|从)(?:QQ|[Qq]群|群里|群内|群聊|这个群|那个群).{0,10}(?:看到|看见|听说|说了|发了|聊了|读到)').hasMatch(text) &&
      !RegExp(r'[?？]|(?:你|帮我|请|再)(?:能不能|能|可以|去|帮我|再)?(?:查|找|翻|看|读|搜)|说了什么|聊了什么').hasMatch(text);

  static final _decline = RegExp(
    r'^(?:请|先|你)?(?:不要|不用|别|无需)(?:再)?(?:查|找|翻|看|读|搜|提)|^(?:如果|假如|假设|比如|[>“「"])|修改代码|如何接入|接口怎么|开发功能');
  static final _channel = RegExp(
    r'群里|群聊|群友|群消息|群记录|群内|这个群|那个群|在群|[qQ]群|私聊记录|qq(?!音乐|飞车|浏览器|邮箱|空间|输入法)', caseSensitive:false);
  static final _ask = RegExp(
    r'(?:提到过?|聊到过?|说起过?).{1,40}(?:吗|么|呢)[?？。 ]*$|'
    r'查|翻|看|读|搜|找|回忆|记得|谁|什么|怎么样|咋样|怎么了|说了|说过|聊了|聊过|有没有|还有吗|最新|记录|消息呢|在聊|哪[个些]|[?？]');
  // "那……呢" alone also starts ordinary personal questions. Require a
  // continuation cue or a question about the preceding conversation.
  static final _continue = RegExp(
    r'^(?:(?:那)?(?:然后呢|后来呢|还有(?:呢|吗|谁|什么|啥)|谁呢|谁(?:说|发|回)的|[他她]们?呢|接着说|继续(?:查|读|看|翻)?|往前翻|再查查|再看看|再翻翻|再往前(?:翻翻?|看看|呢)|上面呢)'
    r'|(?:那|再|还有|然后|后来|上面|刚才|接着|继续|他|她|他们|她们|谁|我|你).{0,24}(?:说了|说过|回了|回复|讲了|聊了|发了|提到|原话|消息|记录|往前翻).{0,10}'
    r'|(?:说了|回了|发了|聊了)(?:什么|啥))[?？。！! ]*$');

  // Replies are newest first. A broken chain must not silently broaden a
  // lookup to every conversation or fall back to another user's archive.
  static Future<({String cue,String cid,int anchor,DateTime reference})?> _resume(
      DatabaseExecutor sql,List<ChatMessage> history,int reset) async {
    String? cid;
    var anchor=0;
    for(var i=0;i+1<history.length;i+=2){
      final reply=history[i], question=history[i+1];
      if(!reply.isAssistant || !question.isUser ||
          question.createdAt.millisecondsSinceEpoch<reset) return null;
      final previous=QqHistoryCatalog.ownerCue(question.content);
      if (previous.isEmpty) return null;
      final namedQuestion = !archiveRequest(previous) && !_continue.hasMatch(previous);
      if (namedQuestion && (!_ask.hasMatch(previous) || _decline.hasMatch(previous) ||
          _narration(previous))) return null;
      final receipts=await sql.rawQuery(
          'SELECT r.source_stamp FROM qq_receipts r JOIN messages m ON m.id=r.message_id '
          'JOIN messages u ON u.id=? WHERE m.id=? AND m.source_revision=r.message_revision '
          'AND m.content=? AND u.content=? AND r.created_at>=? LIMIT 1',
          [question.id,reply.id,reply.content,question.content,reset]);
      if(receipts.isEmpty) return null;
      try {
        final decoded=jsonDecode(receipts.single['source_stamp'] as String);
        if(decoded is! List || decoded.isEmpty || decoded.length>1200) return null;
        final stamps=decoded.map((r)=>Map<String,Object?>.from(r as Map)).toList();
        for(var j=0;j<stamps.length;j+=200){
          if(!await QqArchiveReader(sql).matches(stamps.skip(j).take(200).toList(),resetAt:reset)) return null;
        }
        final ids=[for(final r in stamps) if(r['table']=='qq_archive') r['id']];
        if(ids.isEmpty || ids.length>400) return null;
        final found=await sql.rawQuery('SELECT conversation_id,MIN(seq) AS position,MIN(observed_at) AS oldest '
            'FROM qq_archive WHERE id IN (${List.filled(ids.length,'?').join(',')}) GROUP BY conversation_id',ids);
        if(found.length!=1 || (found.single['oldest'] as int)<reset) return null;
        final id=found.single['conversation_id'] as String;
        if(cid!=null && cid!=id) return null;
        cid=id;
        if(anchor==0) anchor=found.single['position'] as int;
        if (namedQuestion) {
          final directory=await QqHistoryCatalog(sql).list(resetAt:reset);
          final targets=QqHistoryCatalog.namedMatches(previous,directory);
          if (targets.length!=1 || targets.single['id']!=id ||
              (targets.single['name'] as String).runes.length<2) return null;
        }
        if(namedQuestion || archiveRequest(previous)) return (cue:previous,cid:id,anchor:anchor,reference:question.createdAt);
      } catch(_){return null;}
    }
    return null;
  }

  // Explicit tools must use the same verified conversation as automatic
  // follow-ups. The model's rewritten query and cursor do not establish it.
  static Future<({String cue,String cid,int anchor,DateTime reference})?> resumeForTool(
      DatabaseExecutor sql,String latest,String userMessageId) async {
    if(!_continue.hasMatch(latest.trim()) || archiveRequest(latest)) return null;
    final reset=int.tryParse(await BrainWorkFence.value(sql,'conversation_context_reset_at'))??0;
    final rows=await sql.query('messages',
      columns:['id','role','content','created_at','source_revision'],
      where:'created_at>=?',whereArgs:[reset],orderBy:'created_at DESC,id DESC',limit:10);
    final history=rows.map((r)=>ChatMessage.fromDb(r)).toList();
    if(history.isNotEmpty && history.first.isUser && history.first.content.trim()==latest.trim() &&
        (userMessageId.isEmpty || history.first.id==userMessageId)) history.removeAt(0);
    final prior=await _resume(sql,history,reset);
    if(prior==null) throw const FormatException('qq_target_mismatch');
    return prior;
  }

  // A named archive can resolve without returning evidence. Keep this
  // distinct from an ordinary question so a miss never expands to App chat.
  static Future<({String text,QqContextEvidence? evidence,bool lookedUp})> read(
    DatabaseExecutor sql, String query, {String? ownerText, String? previousQuestion,DateTime? now,List<ChatMessage> history=const []}) async {
    final original = ownerText ?? query;
    final user = QqHistoryCatalog.ownerCue(original);
    const none = (text:'', evidence:null, lookedUp:false);
    if (user.isEmpty || _decline.hasMatch(user) || _narration(user)) return none;
    String cue = user;
    String? pinned;
    int? anchor;
    final resetAt=int.tryParse(await BrainWorkFence.value(sql,'conversation_context_reset_at')) ?? 0;
    if (!archiveRequest(user)) {
      if (_continue.hasMatch(user) && history.isNotEmpty) {
        final prior=await _resume(sql,history,resetAt);
        if(prior==null) {
          final previous=history.skip(1).firstOrNull;
          return previous!=null && previous.isUser && archiveRequest(previous.content)
              ? (text:'', evidence:null, lookedUp:true) : none;
        }
        cue=prior.cue;
        pinned=prior.cid;
        now=prior.reference;
        if(user.contains('往前')) anchor=prior.anchor-1;
      } else if (_continue.hasMatch(user) && previousQuestion != null &&
          archiveRequest(previousQuestion)) {
        cue = QqHistoryCatalog.ownerCue(previousQuestion);
      } else if (!_ask.hasMatch(user)) {
        return none;
      }
    }
    final identity={for(final key in ['state_lineage_id','state_generation','runtime_state_epoch_v1',
      'conversation_context_reset_at','conversation_context_reset_count'])key:await BrainWorkFence.value(sql,key)};
    final stamps=<Map<String,Object?>>[];
    final reset = int.tryParse(identity['conversation_context_reset_at'] ?? '') ?? 0;
    if (QqHistoryCatalog.restricted(original)) {
      // A failed or ambiguous lookup of the remaining group must not
      // fall back to recent messages or a full directory of other groups.
      final allowed = await QqHistoryCatalog(sql).listForTurn(original, resetAt: reset);
      if (allowed.length != 1) return (text:'', evidence:null, lookedUp:true);
      pinned = allowed.single['id'] as String;
    } else if (!archiveRequest(cue)) {
      final directory = await QqHistoryCatalog(sql).list(resetAt: reset);
      final named = QqHistoryCatalog.namedMatches(cue, directory);
      if (!named.any((r) => (r['name'] as String).trim().runes.length >= 2)) return none;
    }
    final topic = _archiveShortcut.firstMatch(cue)?[1];
    final subject=RegExp(r'(?:提到过?|说起过?|聊到过?|说过)([^？?，。]{2,40}?)(?:吗|么|呢)?[？?。]?$')
        .firstMatch(cue)?[1]?.trim();
    final keyword = subject != null && subject.isNotEmpty &&
        !RegExp('什么|哪些|谁|啥|怎么|没有').hasMatch(subject) ? subject :
        topic != null && !_ask.hasMatch(topic) ? topic : null;
    final text=await QqArchiveReader(sql).privateContext(cue,stamp:stamps,resetAt:reset,
        keyword:keyword,pinned:pinned,through:anchor,now:now);
    return (text:text,lookedUp:true,evidence:stamps.isEmpty?null:QqContextEvidence(stamps,BrainWorkFence(identity:identity)));
  }
  Future<bool> matches(DatabaseExecutor sql) async {
    if(stamps.length>1200 || !await fence.matches(sql)) return false;
    for(final captured in additionalFences) {if(!await captured.matches(sql)) return false;}
    for(var at=0;at<stamps.length;at+=200) {
      if(!await QqArchiveReader(sql).matches(stamps.skip(at).take(200).toList())) return false;
    }
    return true;
  }
  Future<void> consume(DatabaseExecutor sql,String messageId,int revision,int at) async {
    await sql.insert('qq_receipts',{'id':'$messageId@$revision','message_id':messageId,'message_revision':revision,
      'source_stamp':jsonEncode(stamps),'created_at':at},conflictAlgorithm:ConflictAlgorithm.ignore);
  }
  static Future<bool> usedBy(DatabaseExecutor sql,String messageId,int revision) async {
    // Small legacy/source-store test databases need not own the QQ extension.
    if((await sql.rawQuery("SELECT 1 FROM sqlite_master WHERE type='table' AND name='qq_receipts' LIMIT 1")).isEmpty) return false;
    return (await sql.query('qq_receipts',columns:['id'],where:'message_id=? AND message_revision=?',whereArgs:[messageId,revision],limit:1)).isNotEmpty;
  }
}
