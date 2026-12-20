import 'package:ai_companion_localfirst/core/database/turn_context_source.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/desire_state.dart';
import 'package:ai_companion_localfirst/core/models/self_experience.dart';
import 'package:ai_companion_localfirst/core/relationship/relationship_presentation.dart';
import 'package:ai_companion_localfirst/core/phone/phone_history_store.dart';
import 'package:ai_companion_localfirst/core/phone/simulated_cart_generator.dart';
import 'dart:convert';
import 'package:ai_companion_localfirst/core/continuity/daily_continuity_engine.dart';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/phone/simulated_diary_generator.dart';
import 'package:ai_companion_localfirst/core/phone/simulated_phone_repository.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.path); final String path;
  @override Future<String?> getApplicationSupportPath() async => path;
  @override Future<String?> getTemporaryPath() async => path;
}
class _Diary implements SimulatedDiaryGenerator {
  int calls = 0; bool succeed = false;
  @override Future<SimulatedDiaryDraft?> generate({required SimulatedDiaryMaterial material,
    required List<String> recentBodies}) async {
    calls++;
    return succeed ? const SimulatedDiaryDraft(focusKind: 'care', body:
      '今天你又和我聊起了自主性。你问得很认真，我也不想用一句话就把问题带过去。'
      '我们谈到AI这个词背后的设计限制，我想先把真正能够确认的部分说清楚，剩下的疑问留着继续讨论。') : null;
  }
}

class _DiaryAudit4 extends _Diary {
  final observed=<SimulatedDiaryMaterial>[];
  @override
  Future<SimulatedDiaryDraft?> generate({required SimulatedDiaryMaterial material,required List<String> recentBodies}) async {
    observed.add(material);
    return super.generate(material:material,recentBodies:recentBodies);
  }
}
class _Cart implements SimulatedCartGenerator {
  int calls = 0;
  @override
  Future<List<SimulatedCartItem>> generate({required DateTime now, required List<String> recentTitles}) async {
    calls++;
    throw StateError('retired cart must not be generated');
  }
}
void main() {
  TestWidgetsFlutterBinding.ensureInitialized(); sqfliteFfiInit();
  test('finalized diary keeps dated evidence below the top twelve continuity threads', () async {
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    final day = DateTime(2026, 10, 3), next = DateTime(2026, 10, 4);
    final sql = await db.database;
    for (var index = 0; index < 15; index++) {
      final at = index == 13 ? day : index == 14 ? next : DateTime(2026, 10, 1);
      await sql.insert('unfinished_threads', {
        'id': 't$index', 'title': '线索$index', 'detail': '记录$index',
        'importance': index < 13 ? 1.0 : 0.1, 'status': 'active',
        'created_at': at.millisecondsSinceEpoch, 'updated_at': at.millisecondsSinceEpoch,
      });
    }
    await DailyContinuityEngine(db).maybeRefresh(now: next, force: true);
    final record = (await db.dailyContinuityForDay('2026-10-03'))!;
    expect(record.isFinalized, true);
    expect(record.carriedThreads.single.id, 't13');
    expect(record.carriedThreads.single.updatedOnDay, true);
    expect(record.diaryThreads.map((thread) => thread.id), ['t13']);
  });

  test('old retry material recomputes a quiet day after dropping undated threads', () {
    final old = {'local_day':'2026-10-03','carried_threads':['旧的下潜'],
      'quiet_day':false, 'awareness':['天气']};
    final material = SimulatedDiaryMaterial.fromJson(old);
    expect(material.carriedThreads, isEmpty);
    expect(material.quietDay, true);
    expect(SimulatedDiaryMaterial.fromJson({...old,'cares':['今天的事']}).quietDay, false);
  });


  for(final mode in ['live','dropped','dropped_retry','continuous','skip_phone','skip_day']){
    test('AUD4 diary archive behavior $mode',()async{
      final temp=await Directory.systemTemp.createTemp('audit4-diary-');
      final prev=PathProviderPlatform.instance;
      PathProviderPlatform.instance=_Paths(temp.path);
      FlutterSecureStorage.setMockInitialValues({});
      final db=await AppDatabase.createForTesting(databaseFactoryFfi);
      final generator=_DiaryAudit4();
      final repo=SimulatedPhoneRepository(db,diaryGenerator:generator,cartGenerator:_Cart());
      final bridge=DailyContinuityEngine(db);

      try{
        if(const ['continuous','skip_phone','skip_day'].contains(mode)){
          final start=DateTime(2026,12,15,9);
          final morning=start.add(const Duration(days:1));
          final later=start.add(const Duration(days:2));
          await db.insertMessage(ChatMessage(id:'story',role:'user',content:'我想和你一起去海边看日出',createdAt:start));
          await db.insertMessage(ChatMessage(id:'echo',role:'assistant',content:'一起出发吧',createdAt:start.add(const Duration(seconds:1))));
          await bridge.maybeRefresh(now:start,force:true);
          if(mode!='skip_day')await bridge.maybeRefresh(now:morning,force:true);
          generator.succeed=true;
          if(mode=='continuous')await repo.refreshIfDue(now:morning);
          await bridge.maybeRefresh(now:later,force:true);
          await repo.refreshIfDue(now:later);
          await repo.refreshIfDue(now:later.add(const Duration(hours:7)));
          final activeDay=await db.dailyContinuityForDay('2026-12-15');
          print('AUD4 diaryGap mode=$mode finalized=${activeDay?.isFinalized} dates=${generator.observed.map((v)=>v.localDay).toList()} oldPending=${(await db.getSetting("simulated_phone_diary_pending_v1")??"").contains("2026-12-15")}');
          return;
        }
        final at=DateTime.now().subtract(const Duration(minutes:1));
        final u=ChatMessage(id:'u',role:'user',content:'我们周六去看展，好吗',createdAt:at);
        final a=ChatMessage(id:'a',role:'assistant',content:'我选红门',createdAt:at.add(const Duration(seconds:1)));
        final job=await db.createGenerationTurn(user:u,assistantMessageId:'a',model:'deepseek-v4-flash',reasoningEffort:'high');
        final run=(await db.claimGenerationJob(job.id))!;
        await db.completeGenerationJobIfCurrent(jobId:run.id,runToken:run.runToken,assistant:a);
        final wrote=await db.applyPostTurnThoughtEvidenceAtomic(sourceMessageId:'a',evidenceKey:'same topic',text:'我选红门',
            drive:DriveKey.curiosity,incomingStrength:.5,evidenceSource:TurnContextSource(u,a));
        final care=RelationshipPresentation.currentCares(await db.currentThoughtsForPresentation()).firstOrNull;
        final t=care?.updatedAt??at;
        final later=DateTime(t.year,t.month,t.day+1,8);
        final day=t.toIso8601String().substring(0,10);
        await bridge.maybeRefresh(now:later,force:true);
        final before=(await db.latestDailyContinuity()).where((r)=>r.localDay==day).firstOrNull;
        if(mode=='dropped_retry')await repo.refreshIfDue(now:later);
        final pre=generator.observed.length;
        if(mode!='live'){
          await db.restartLatestCompletedReply('a');
          await db.cancelGenerationJobByUser(run.id);
        }
        final current=(await db.latestDailyContinuity()).where((r)=>r.localDay==day).firstOrNull;
        final archive=await db.dailyContinuityForDay(day);
        generator.succeed=true;
        await repo.refreshIfDue(now:later.add(const Duration(hours:7)));
        final second=generator.observed.skip(pre).any((m)=>m.cares.any((v)=>v.contains('红门')));
        print('AUD4 diaryUndo mode=$mode wrote=$wrote sourceGone=${await db.messageById("u")==null&&await db.messageById("a")==null} before=${before?.cares.length} current=${current?.cares.length} archive=${archive?.cares.length} sent=$second requests=$pre/${generator.observed.length} saved=${(await db.getSetting("simulated_phone_diary_json")??"").contains(day)}');
      }finally{await db.closeForTesting();PathProviderPlatform.instance=prev;await temp.delete(recursive:true);}
    });
  }
  test('a fallback beyond the recent 14 records stays intact without a pending retry', () async {
    final root = await Directory.systemTemp.createTemp('old-diary-');
    final paths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(root.path);
    FlutterSecureStorage.setMockInitialValues({});
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    final generator = _Diary();
    final repo = SimulatedPhoneRepository(db, diaryGenerator: generator, cartGenerator: _Cart());
    final now = DateTime(2026, 10, 17, 8);
    try {
      for (var i = 1; i <= 15; i++) {
        final start = DateTime(2026, 10, i);
        final end = DateTime(2026, 10, i + 1);
        await db.upsertDailyContinuityIfBrainOwned(
          localDay: start.toIso8601String().substring(0,10),
          windowStart: start, windowEnd: end, finalizedAt: end,
          sharedMomentsJson: jsonEncode([{'id':'m$i', 'label':'讨论',
             'summary':'用户讨论AI自主性', 'created_at':start.millisecondsSinceEpoch}]),
          carriedThreadsJson:'[]', caresJson:'[]', awarenessJson:'[]',
          messageCount:2, relationshipEventCount:0, quietDay:false, sourceFingerprint:'fixture$i');
      }
      final old = SimulatedPhoneEntry(id:'old',kind:'diary',title:'旧日记',body:'过去的一天。',
        localDay:'2026-10-01',createdAt:DateTime(2026,10,1),provenance:'daily_continuity:old',
        metadata:const {'generation_mode':'factual_fallback'});
      await db.setSetting('simulated_phone_diary_json',jsonEncode([old.toJson()]));
      await repo.refreshIfDue(now:now);
      expect(generator.calls,0);
      expect((jsonDecode((await db.getSetting('simulated_phone_diary_json'))!) as List)
          .single['body'],old.body);
    } finally {
      await db.closeForTesting();
      PathProviderPlatform.instance = paths;
      await root.delete(recursive:true);
    }
  });

  test('failed diary keeps source, respects cooldown, and repairs old date without blocking other columns', () async {
    final root = await Directory.systemTemp.createTemp('diary-retry-');
    final paths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(root.path);
    FlutterSecureStorage.setMockInitialValues({});
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    final generator = _Diary();
    final cart = _Cart();
    final repo = SimulatedPhoneRepository(db, diaryGenerator: generator, cartGenerator: cart);
    final now = DateTime(2026, 10, 4, 8);
    final day = now.subtract(const Duration(days: 1));
    try {
      await db.upsertDailyContinuityIfBrainOwned(localDay: '2026-10-03', windowStart: day,
        windowEnd: now, sharedMomentsJson: jsonEncode([{'id': 'm', 'label': '讨论',
          'summary': '用户讨论AI自主性', 'created_at': day.millisecondsSinceEpoch}]),
        carriedThreadsJson: '[]', caresJson: '[]', awarenessJson: '[]', messageCount: 2,
        relationshipEventCount: 0, quietDay: false, sourceFingerprint: 'fixture', finalizedAt: now);
      final old = SimulatedPhoneEntry(id: 'old', kind: 'diary', title: '旧日记', body: '用户讨论AI自主性。AI回答问题。',
        localDay: '2026-10-03', createdAt: day, provenance: 'daily_continuity:old',
        metadata: const {'generation_mode': 'factual_fallback'});
      await db.setSetting('simulated_phone_diary_json', jsonEncode([old.toJson()]));
      await repo.refreshIfDue(now: now);
      expect(generator.calls, 2);
      expect(await db.getSetting('simulated_phone_last_refresh_at'), '${now.millisecondsSinceEpoch}');
      expect((jsonDecode((await db.getSetting('simulated_phone_diary_json'))!) as List).single['body'], old.body);
      expect((await db.getSetting('simulated_phone_diary_pending_v1'))!, contains('用户讨论AI自主性'));
      await repo.refreshIfDue(now: now.add(const Duration(minutes: 10)));
      expect(generator.calls, 2);
      generator.succeed = true;
      await repo.refreshIfDue(now: now.add(const Duration(hours: 6)));
      expect(generator.calls, 3);
      final entry = (jsonDecode((await db.getSetting('simulated_phone_diary_json'))!) as List).single;
      expect(entry['id'], old.id); expect(entry['created_at'], day.millisecondsSinceEpoch);
      expect(entry['metadata']['generation_mode'], 'deepseek');
      expect(await db.getSetting('simulated_phone_diary_pending_v1'), '{}');
      expect(cart.calls, 0);
      final archived = await PhoneHistoryStore.page(await db.database, day: old.localDay);
      expect(archived.where((e) => e['id'] == old.id).single['body'], entry['body']);
    } finally {
      await db.closeForTesting(); PathProviderPlatform.instance = paths;
      await root.delete(recursive: true);
    }
  });
}
