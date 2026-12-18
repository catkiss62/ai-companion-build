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
    if(base.concreteItemCount<4 && start<next.millisecondsSinceEpoch) {
      final ids=await sql.rawQuery(
        "SELECT id FROM messages WHERE created_at>=? AND created_at<? AND "
        "((role='user' AND is_proactive=0) OR (role='assistant' AND is_proactive=1 "
        "AND proactive_intent='social_share' AND (id GLOB 'fishbowl:*' OR id GLOB 'cedar-share:*'))) "
        "ORDER BY created_at DESC,id DESC LIMIT 96",[start,next.millisecondsSinceEpoch]);
      final candidates=<({int score,String kind,String text,LocalSourceGuard check})>[];
      final island=service ?? IslandService.instance;
      Map<String,dynamic>? binding;
      var checked=false;
      for(final raw in await ConversationSourceStore.materialsById(sql,ids.map((r)=>r['id'] as String))){
        final m=QqContextEvidence.projected(raw).message;
        final src=raw.source;
        if(!src.mayGrow || src.stamp.ingestSeq<=0 || ExperienceSourcePolicy.report(m.id)) continue;
        final text=m.content.trim();
        if(text.runes.length<5 || text.runes.length>260 || text.contains('http')) continue;
        String kind;
        var score=1;
        LocalSourceGuard check=src.matches;
        if(m.isUser){
          if(src.assistantMessageId==null || !RegExp('我|一起|记住|说好|改成|约好|纠正').hasMatch(text) ||
              RegExp(r'^(?:假如|假设|如果|转发|引用|[>「“])').hasMatch(text)) continue;
          kind='interaction';
          score=RegExp('一起|说好|约好|我喜欢|我想|我希望|我决定|更正|改成|我其实|我自己').hasMatch(text)?3:1;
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
        candidates.add((score:score,kind:kind,text:text,check:check));
      }
      // One delivered ID is one candidate, including bookmarked shares.
      // Equal priorities keep the original chronological order.
      for(final rank in [3,1]){
        for(final item in candidates.where((c)=>c.score==rank)){
          if(extras.length>=3 || base.concreteItemCount+extras.length>=4) break;
          if((counts[item.kind]??0)>=(item.kind=='interaction'?2:1)) continue;
          if([...base.sharedMoments,...extras].any((v)=>v.contains(item.text))) continue;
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
      sharedMoments:[...base.sharedMoments,...extras],cares:base.cares,carriedThreads:base.carriedThreads,
      awareness:base.awareness,messageCount:base.messageCount,relationshipEventCount:base.relationshipEventCount,
      quietDay:base.quietDay && extras.isEmpty),counts,valid);
  }
}
