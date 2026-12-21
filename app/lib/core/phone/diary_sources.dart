import '../models/daily_continuity.dart';
import 'package:sqflite/sqflite.dart';
import '../database/brain_work_fence.dart';
import '../database/conversation_source_store.dart';
import '../database/qq_context_evidence.dart';
import '../fishbowl/island_service.dart';
import '../memory/experience_source_policy.dart';
import 'simulated_diary_generator.dart';

/// Ephemeral candidates only. Never persist excerpts in retry state.
class DiarySources {
  DiarySources(this.material,this.counts,this.matches);
  final SimulatedDiaryMaterial material;
  final Map<String,int> counts;
  final LocalSourceGuard matches;

  static final _correction=RegExp(
      r'更正|纠正|改成|改到|取消|不去了|不去啦|不约了|改期|作废|不去(?=[^，。！？,!?]{1,18}[了啦](?:[，。！,!]|$))');
  static final _bareCancellation=RegExp(
      r'^(?:我(?:们)?)?(?:不去了|不去啦|取消了|不约了|作废了?)[。！!~～]*$');
  static final _date=RegExp(r'(?:星期|周|礼拜)[一二三四五六日天]|今天|明天|后天|\d{1,2}[号日]');
  static bool _bareMove(String text) => RegExp(r'^(?:更正[，,]?)?(?:改成|改到|改期到)[。！!~～]*$')
      .hasMatch(text.replaceAll(_date, ''));
  static bool _samePlan(String earlier,String correction){
    if(!RegExp('想|约|说好|一起|打算|决定|希望|去').hasMatch(earlier)) return false;
    if (_bareCancellation.hasMatch(correction) || _bareMove(correction)) return true;
    Set<String> days(String text)=>_date.allMatches(text)
        .map((m)=>m[0]!.replaceAll(RegExp('星期|礼拜'),'周').replaceAll('周天','周日')).toSet();
    final first=days(earlier),last=days(correction);
    if(first.isNotEmpty && last.isNotEmpty && first.intersection(last).isEmpty &&
        !RegExp('改成|改到|改期').hasMatch(correction)) return false;
    // Require a shared subject, or a bare date-based change with exactly
    // one possible appointment. "周六不去看电影" must not cancel a walk.
    final subject=correction.replaceAll(_date,' ').replaceAll(_correction,' ')
        .replaceAll(RegExp(r'[，。！？、\s,!.？]|我们|我|不去|不要|一起|打算|了|再|去'),' ');
    final terms=RegExp(r'[一-鿿a-zA-Z0-9]{2,}').allMatches(subject);
    if(terms.isEmpty) return first.intersection(last).isNotEmpty;
    return terms.any((term)=>earlier.contains(term[0]!));
  }

  static Future<DiarySources> collect(DatabaseExecutor sql,SimulatedDiaryMaterial base,
      {IslandService? service,DailyContinuityRecord? record}) async {
    final day=DateTime.parse(base.localDay);
    final next=DateTime(day.year,day.month,day.day+1);
    final reset=await BrainWorkFence.value(sql,'conversation_context_reset_at');
    final floor=int.tryParse(reset) ?? 0;
    final start=day.millisecondsSinceEpoch>floor ? day.millisecondsSinceEpoch : floor;
    final dayRows=await sql.query('daily_continuity',columns:['id','updated_at','source_fingerprint','finalized_at'],
        where:'local_day=?',whereArgs:[base.localDay],limit:1);
    final counts={'moment':base.sharedMoments.length,'care':base.cares.length,
      'thread':base.carriedThreads.length,'awareness':base.awareness.length};
    final extras=<String>[];
    final guards=<LocalSourceGuard>[];
    final moments = [...base.sharedMoments], cares = [...base.cares];
    final threads = [...base.carriedThreads];
    final full = base.concreteItemCount >= 4;
    // A full day has no spare slot, but a correction must still accompany
    // its original plan. Skip reading media/shares when only checking edits.
    if(start<next.millisecondsSinceEpoch && (!full || (await sql.rawQuery(
      "SELECT 1 FROM messages WHERE created_at>=? AND created_at<? AND role='user' AND "
      "(content LIKE '%不去%' OR content LIKE '%取消%' OR content LIKE '%改%' OR "
      "content LIKE '%不约%' OR content LIKE '%作废%' OR content LIKE '%更正%' OR content LIKE '%纠正%') LIMIT 1",
      [start,next.millisecondsSinceEpoch])).isNotEmpty)) {
      // Preserve earlier parts of the day even after a long evening of
      // short exchanges. Newest first, with the same reset fence per slice.
      final ids=<String>[];
      for(var hour=18;hour>=0;hour-=6){
        final from=DateTime(day.year,day.month,day.day,hour).millisecondsSinceEpoch;
        final until=DateTime(day.year,day.month,day.day,hour+6).millisecondsSinceEpoch;
        if(until<=start) continue;
        final rows=await sql.rawQuery(
          "SELECT id FROM messages WHERE created_at>=? AND created_at<? AND "
          "${full ? "role='user' AND " : ""}"
          "(length(trim(content))>=4 OR trim(content) IN ('不去了','不去啦','取消了','不约了','作废了','作废')) AND "
          "((role='user' AND is_proactive=0) OR (role='assistant' AND is_proactive=1 "
          "AND proactive_intent='social_share' AND (id GLOB 'fishbowl:*' OR id GLOB 'cedar-share:*'))) "
          "ORDER BY created_at DESC,id DESC LIMIT 48",[from<start?start:from,until]);
        ids.addAll(rows.map((r)=>r['id'] as String));
      }
      final candidates=<({int score,String kind,String text,DateTime at,LocalSourceGuard check,List<String> chain})>[];
      final island=service ?? IslandService.instance;
      Map<String,dynamic>? binding;
      var checked=false;
      for(final raw in await ConversationSourceStore.materialsById(sql,ids)){
        final m=QqContextEvidence.projected(raw).message;
        final src=raw.source;
        if(!src.mayGrow || src.stamp.ingestSeq<=0 || ExperienceSourcePolicy.report(m.id)) continue;
        final text=m.content.trim();
        final correction=m.isUser && _correction.hasMatch(text);
        if(text.runes.length<(correction?2:5) || text.runes.length>260 || text.contains('http')) continue;
        if (correction && RegExp(r'取消了吗|不去了吗|[?？]$').hasMatch(text)) continue;
        String kind;
        var score=1;
        LocalSourceGuard check=src.matches;
        if(m.isUser){
          if(src.assistantMessageId==null || (!correction && !RegExp('我|一起|记住|说好|改成|约好|纠正').hasMatch(text)) ||
              RegExp(r'^(?:假如|假设|如果|转发|引用|[>「“])').hasMatch(text)) continue;
          kind='interaction';
          score=correction?4:RegExp('一起|说好|约好|我喜欢|我想|我希望|我决定|更正|改成|我其实|我自己').hasMatch(text)?3:1;
        }else if(m.id.startsWith('fishbowl:')){
          if(!checked){
            checked=true;
            try {binding=await island.current();} catch(_){continue;}
          }
          final nonce=binding?['binding'],fish=binding?['id'];
          if(binding?['enabled']!=true || nonce is! String || fish is! String ||
              !m.id.startsWith('fishbowl:$fish:')) continue;
          kind='island_share';
          check=(tx) async => await src.matches(tx) && await island.activeBinding(nonce);
        }else{
          if(!await ExperienceSourcePolicy.allows(sql,m.id))continue;
          kind='game_share';
          check=(tx) async => await src.matches(tx) && await ExperienceSourcePolicy.allows(tx,m.id);
        }
        candidates.add((score:score,kind:kind,text:text,at:m.createdAt,check:check,chain:[text]));
      }
      // Process oldest first, while retaining newest-first selection order.
      // A move and its original now form one candidate, so an adjacent
      // cancellation can extend the chain. Every link must still be live.
      for(var i=candidates.length-1;i>=0;i--){
        final update=candidates[i];
        if(update.score!=4) continue;
        final matches=<int>[
          for(var j=i+1;j<candidates.length;j++)
            if(candidates[j].kind=='interaction' &&
                (candidates[j].score!=4 || candidates[j].chain.length>1) &&
                _samePlan(candidates[j].text,update.text)) j,
        ];
        if (_bareCancellation.hasMatch(update.text) || _bareMove(update.text)) {
          final earlier = matches.length == 1 ? candidates[matches.single] : null;
          if (earlier == null || !update.at.isAfter(earlier.at) ||
              (await sql.rawQuery(
                "SELECT 1 FROM messages WHERE role='user' AND created_at>? AND created_at<? LIMIT 1",
                [earlier.at.millisecondsSinceEpoch,update.at.millisecondsSinceEpoch])).isNotEmpty) {
            candidates.removeAt(i);
            continue;
          }
        }
        if(matches.length!=1) continue;
        final original=candidates.removeAt(matches.single);
        final chain = [...original.chain, update.text];
        candidates[i]=(score:4,kind:update.kind,at:update.at,chain:chain,
            text:'先说「${chain.join('」，后来更正为「')}」（以更正为准）',
            check:(tx) async=> await original.check(tx) && await update.check(tx));
      }
      // Amend the matching item in place, including when all slots are
      // already used. Do not let a bare "不去了" rewrite an unrelated topic.
      final revised = <String>{};
      for (final item in candidates.where((c) => c.chain.length > 1)) {
        final plan = item.chain.first;
        final subject = plan.replaceAll(_date, '').replaceAll(
            RegExp(r'我们|我|一起|想|说好|约好|打算|决定|希望|去|[，。！、,.! ]'), '');
        for (final list in [moments, cares, threads]) {
          for (var i = 0; i < list.length; i++) {
            final old = list[i];
            if (old.contains(plan) || (subject.length >= 2 && old.contains(subject) &&
                candidates.where((c) => c.kind == 'interaction' && c.chain.first.contains(subject)).length == 1 &&
                _date.allMatches(old).every((m) => item.chain.any((part) => part.contains(m[0]!))))) {
              list[i] = '$old（当日修订：${item.text}）';
              if (revised.add(item.text)) guards.add(item.check);
            }
          }
        }
      }
      // One delivered ID is one candidate, including bookmarked shares.
      for(final rank in [4,3,1]){
        for(final item in candidates.where((c)=>c.score==rank)){
          if(extras.length>=3 || base.concreteItemCount+extras.length>=4) break;
          // A delivered island share is just ordinary material. No island
          // quota, bonus, penalty or reserved slot; the day-wide limit applies.
          if(item.kind=='interaction' && (counts[item.kind]??0)>=2) continue;
          if(item.kind=='game_share' && (counts[item.kind]??0)>=1) continue;
          if(revised.contains(item.text) || [...moments,...extras].any((v)=>v.contains(item.text))) continue;
          extras.add((item.kind=='interaction'?'用户当日原话：':'我当日主动分享过：')+item.text);
          counts.update(item.kind,(n)=>n+1,ifAbsent:()=>1);
          guards.add(item.check);
        }
      }
    }
    Future<bool> valid(DatabaseExecutor tx) async {
      if(await BrainWorkFence.value(tx,'conversation_context_reset_at')!=reset) return false;
      if(record!=null && (dayRows.isEmpty || !record.isFinalized ||
          dayRows.single['id']!=record.id ||
          dayRows.single['updated_at']!=record.updatedAt.millisecondsSinceEpoch ||
          dayRows.single['source_fingerprint']!=record.sourceFingerprint)) return false;
      final current=await tx.query('daily_continuity',columns:['id','updated_at','source_fingerprint','finalized_at'],
          where:'local_day=?',whereArgs:[base.localDay],limit:1);
      if(current.length!=dayRows.length || current.isNotEmpty &&
          current.single.keys.any((k)=>current.single[k]!=dayRows.single[k])) return false;
      for(final guard in guards) {if(!await guard(tx)) return false;}
      return true;
    }
    return DiarySources(SimulatedDiaryMaterial(localDay:base.localDay,
      sharedMoments:[...moments,...extras],cares:cares,carriedThreads:threads,
      awareness:base.awareness,messageCount:base.messageCount,relationshipEventCount:base.relationshipEventCount,
      quietDay:base.quietDay && extras.isEmpty),counts,valid);
  }
}
