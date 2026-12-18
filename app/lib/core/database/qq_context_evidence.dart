import 'dart:convert';
import 'package:sqflite/sqflite.dart';
import '../../integrations/qq_private/qq_archive_reader.dart';
import '../../integrations/qq_private/qq_history_catalog.dart';
import 'brain_work_fence.dart';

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
    final q = raw.trim();
    if (q.isEmpty || _decline.hasMatch(q)) return false;
    if (!_channel.hasMatch(q) && RegExp('qq(音乐|飞车|浏览器|邮箱|空间|输入法)',caseSensitive:false).hasMatch(q)) return false;
    return QqHistoryCatalog.request(q) ||
        (_channel.hasMatch(q) && _ask.hasMatch(q));
  }

  static bool independentOriginal(String content) =>
      !archiveRequest(content) &&
      !RegExp(r'^(?:转发|引用|聊天记录|[>「“])|(?:群友|群里|私聊|网友|别人|他|她)(?:在群里)?(?:发来|说[：:了过]?|转发|发的)|(?:群聊|群记录|聊天记录)[：:]')
          .hasMatch(content.trim());

  static final _decline = RegExp(
    r'^(?:请|先|你)?(?:不要|不用|别|无需)(?:再)?(?:查|找|翻|看|读|搜|提)|^(?:假如|假设|比如|[>“「"])|修改代码|如何接入|接口怎么|开发功能');
  static final _channel = RegExp(
    r'群里|群聊|群友|群消息|群记录|群内|这个群|那个群|在群|[qQ]群|私聊记录|qq(?!音乐|飞车|浏览器|邮箱|空间|输入法)', caseSensitive:false);
  static final _ask = RegExp(
    r'查|翻|看|读|搜|找|回忆|记得|谁|什么|怎么样|咋样|怎么了|说了|说过|聊了|聊过|有没有|还有吗|最新|记录|消息呢|在聊|哪[个些]|[?？]');
  static final _continue = RegExp(
    r'^(?:那|再|还有|然后|后来|上面|刚才|接着|继续|他|她|他们|她们|谁|说了啥|说了什么).{0,28}(?:呢|吗|说了什么|说了啥|回了什么|有回复|查查|看看|翻翻|继续查|再往前|接着说|[?？])[。？！!? ]*$|^(?:然后呢|还有呢|继续查|再往前翻|接着说)[?？。！ ]*$');

  static Future<({String text,QqContextEvidence? evidence})> read(
    DatabaseExecutor sql, String query, {String? ownerText, String? previousQuestion}) async {
    final user = (ownerText ?? query).trim();
    const none = (text:'', evidence:null);
    if (user.isEmpty || _decline.hasMatch(user)) return none;
    String cue = user;
    if (!archiveRequest(user)) {
      if (_continue.hasMatch(user) && previousQuestion != null &&
          archiveRequest(previousQuestion)) {
        cue = '$previousQuestion\n$user';
      } else if (!_ask.hasMatch(user)) {
        return none;
      }
    }
    final identity={for(final key in ['state_lineage_id','state_generation','runtime_state_epoch_v1',
      'conversation_context_reset_at','conversation_context_reset_count'])key:await BrainWorkFence.value(sql,key)};
    final stamps=<Map<String,Object?>>[];
    final reset = int.tryParse(identity['conversation_context_reset_at'] ?? '') ?? 0;
    if (!archiveRequest(cue)) {
      final directory = await QqHistoryCatalog(sql).list(resetAt: reset);
      final named = QqHistoryCatalog.namedMatches(cue, directory);
      if (!named.any((r) => (r['name'] as String).trim().runes.length >= 2)) return none;
    }
    final text=await QqArchiveReader(sql).privateContext(cue,stamp:stamps,resetAt:reset);
    return (text:text,evidence:stamps.isEmpty?null:QqContextEvidence(stamps,BrainWorkFence(identity:identity)));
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
