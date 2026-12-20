import 'package:ai_companion_localfirst/core/agent/work_host_actions.dart';
import 'package:ai_companion_localfirst/core/ai/generation_cancellation.dart';
import 'dart:async';
import 'dart:convert';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/phone/calendar_reminder_followup.dart';
import 'package:ai_companion_localfirst/core/phone/calendar_reminder_state.dart';
import 'package:ai_companion_localfirst/core/phone/calendar_reminder_store.dart';
import 'package:ai_companion_localfirst/core/ai/prompt_builder.dart';
import 'package:ai_companion_localfirst/core/ai/chat_api_provider.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();sqfliteFfiInit();
  const channel=MethodChannel('ai_companion/system');
  late AppDatabase db;
  late Map<String,Object?> snapshot;
  late Map<String,Object?> event;
  late DateTime start;
  var notifications=0;
  var lastNotification = <String, Object?>{};
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    db=await AppDatabase.createForTesting(databaseFactoryFfi);
    start=DateTime.now().subtract(const Duration(seconds:10));
    final due=DateTime(start.year,start.month,start.day,start.hour,start.minute);
    event={'id':'test','occurrence':'test:${due.millisecondsSinceEpoch}','title':'出发',
      'startedAt':start.millisecondsSinceEpoch,'scheduledAt':due.millisecondsSinceEpoch,
      'status':'ringing','delivery':'pending'};
    snapshot={'revision':await CalendarReminderStateStore.revision(await db.database),'sequence':1,'records':[event]};
    notifications=0; lastNotification = {};
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel,(call) async {
      if(call.method=='calendarReminderState') return jsonDecode(jsonEncode(snapshot));
      if(call.method=='markCalendarReminderDelivery') {
        final args=Map<String,Object?>.from(call.arguments as Map);
        if(args['revision']==snapshot['revision']) { event['delivery']=args['outcome'];snapshot['sequence']=(snapshot['sequence'] as int)+1; }
      }
      if(call.method=='postCompanionNotification') {
        notifications++; lastNotification = Map<String, Object?>.from(call.arguments as Map);
      }
      if(call.method=='syncCalendarReminders') return true;
      return null;
    });
    await CalendarReminderStore(db).save([CalendarReminder(id:'test',title:'出发',year:due.year,month:due.month,
        day:due.day,yearly:false,hour:due.hour,minute:due.minute)]);
  });
  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel,null);
    await db.closeForTesting();
  });
  void finishEvent(String status) {
    event['status']=status;event['stoppedAt']=DateTime.now().millisecondsSinceEpoch;
    event[status=='confirmed'?'confirmedAt':'timedOutAt']=event['stoppedAt'];
    snapshot['sequence']=(snapshot['sequence'] as int)+1;
  }
  ChatMessage reply(String id,DateTime now) => ChatMessage(id:id,role:'assistant',content:'聊天',createdAt:now,isProactive:true);


  for(final mode in ['reference','change','cancel','unrelated']){
    test('AUD4 reminder followup $mode',()async{
      final store=CalendarReminderStore(db);
      final list=await store.load();
      final x=list.single;
      final instant=DateTime.fromMillisecondsSinceEpoch(event['scheduledAt'] as int);
      final later=instant.add(const Duration(days:1));
      CalendarReminder other(String id)=>CalendarReminder(id:id,title:'看展',year:later.year,
         month:later.month,day:later.day,hour:later.hour,minute:later.minute,yearly:false);
      var requests=0;
      var clock=start.add(const Duration(seconds:10));
      var valid=true;
      CalendarReminderFollowup make()=>CalendarReminderFollowup(db,now:()=>clock,generator:(messages,current,id) async{
        requests++;
        if(requests==1){
          if(mode=='change') await store.save([other(x.id)]);
          if(mode=='cancel') await store.save(const []);
          if(mode=='unrelated') await store.save([x,other('extra')]);
          if(mode=='reference') await store.save(list);
          valid=await current();
        }
        return (text:'出发的时间到了，路上小心。',model:'fixture');
      });
      await make().deliverOne();
      final first=event['delivery'];
      await make().deliverOne();
      clock=clock.add(const Duration(minutes:2));
      await make().deliverOne();
      await make().deliverOne();
      final m=await db.messageById('calendar-reminder:${event["occurrence"]}');
      print('AUD4 reminder mode=$mode valid=$valid first=$first final=${event["delivery"]} calls=$requests posted=$notifications saved=${m!=null}');
    });
  }

  for(final mode in ['fresh','oldAfterCancel','oldAfterChange']){
    test('AUD4 reminder sync $mode',()async{
      final store=CalendarReminderStore(db);
      final captures=<String>[],revisions=<String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel,(call) async {
        if(call.method=='syncCalendarReminders') {
          final payload=call.arguments as Map;
          revisions.add(payload['revision'].toString());
          captures.add((payload['entries'] as List).map((e)=>(e as Map)['title']).join('+'));
          return true;
        }
        return null;
      });
      await store.save(const [CalendarReminder(id:'test',title:'原定明早',year:2031,month:5,day:31,hour:9,minute:10,yearly:false)]);
      final stale=await store.load();
      captures.clear();
      revisions.clear();
      final other=CalendarReminder(id:'test',title:'改到明天',year:2031,month:6,day:1,hour:9,minute:10,yearly:false);
      await store.save(mode=='oldAfterChange'?[other]:const <CalendarReminder>[]);
      await store.sync(mode=='fresh'?null:stale);
      print('AUD4 reminder mirror=$mode calls=${captures.length} sameRevision=${revisions.toSet().length==1} nativeInputs=$captures actual=${(await store.load()).map((e)=>e.title).toList()}');
    });
  }

  test('AUD4 reminder simultaneous entrance',()async{
    var calls=0;
    CalendarReminderFollowup make()=>CalendarReminderFollowup(db,generator:(messages,current,id) async{
      calls++;
      await Future<void>.delayed(const Duration(milliseconds:40));
      return (text:'出发的时间到了。',model:'test');
    });
    await Future.wait([make().deliverOne(),make().deliverOne()]);
    await make().deliverOne();
    final rows=await (await db.database).query('messages',columns:['id'],where:'id = ?',whereArgs:['calendar-reminder:${event["occurrence"]}']);
    print('AUD4 reminder simultaneous calls=$calls status=${event["delivery"]} posted=$notifications count=${rows.length}');
  });

  test('AUD4 reminder civil midnight checkpoint',()async{
    const timed=CalendarReminder(id:'trip',title:'出发',year:2026,month:12,day:20,hour:23,minute:59,yearly:false);
    const daily=CalendarReminder(id:'meal',title:'回家',year:2026,month:12,day:20,hour:23,minute:59,yearly:false,recurrence:'daily');
    final a=DateTime(2026,12,20,23,58);
    final b=DateTime(2026,12,21,0,1);
    final d=timed.nextOccurrence(a)!;
    final state=CalendarReminderState({'records':[
      {'occurrence':'trip:${d.millisecondsSinceEpoch}','startedAt':d.millisecondsSinceEpoch,'status':'timed_out',
        'delivery':'pending','scheduledAt':d.millisecondsSinceEpoch,'title':'出发',
        'stoppedAt':d.add(const Duration(minutes:5)).millisecondsSinceEpoch}
    ]});
    print('AUD4 reminder midnight before=${timed.nextOccurrence(a)} onceAfter=${timed.nextOccurrence(b)} repeatAfter=${daily.nextOccurrence(b)} startedLate=${state.records.first.eligible(b.add(const Duration(minutes:7)))} expired=${state.records.first.eligible(b.add(const Duration(hours:12)))}');
  });

  test('AUD4 reminder work action scope',(){
    for(final text in ['明天九点提醒我带资料','明天九点提醒我整理资料','明天九点提醒我不要迟到','明天九点提醒我别迟到','明天九点提醒我看看邮件','不要提醒我喝水','怎么设置喝水提醒','给我写一段提醒我喝水的示例代码','明天九点提醒我吃药']){
      print('AUD4 remedy command=$text actions=${WorkHostActions.requested(text)}');
    }
  });
  for(final mode in ['once','weekly','paused']){
    test('AUD4 remedy schedule $mode',()async{
      final store=CalendarReminderStore(db);
      await store.save(const []);
      const initial='明天九点提醒我喝水';
      const update='把喝水提醒改到明天十点';
      final token=GenerationCancellationToken();
      final add=WorkHostActions(db,'first','thread',WorkHostActions.requested(initial),token,goal:initial);
      final edit=WorkHostActions(db,'later','thread',WorkHostActions.requested(update),token,goal:update);
      final tomorrow=DateTime.now().add(const Duration(days:1));
      final stamp=tomorrow.toIso8601String().substring(0,10);
      await add.execute({'action':'remind','text':'喝水','local_time':'${stamp}T09:00'});
      final row=(await store.load()).single;
      final intended=CalendarReminder.fromJson({...row.toJson(),'repeat':mode=='weekly'?'weekly':'once',
        'weekdays':[tomorrow.weekday],'enabled':mode!='paused'});
      await store.save([intended]);
      var verdict='accepted';
      try{
        await edit.execute({'action':'reschedule','target':'喝水','local_time':'${stamp}T10:00'});
      }on FormatException catch (e){ verdict=e.message; }
      final end=(await store.load()).single;
      print('AUD4 remedy schedule=$mode verdict=$verdict before=${intended.repeat}/${intended.enabled} after=${end.repeat}/${end.enabled} hour=${end.hour} days=${end.weekdays}');
    });
  }
  for(final size in [80,81]){
    test('AUD4 remedy title $size',()async{
      final store=CalendarReminderStore(db);
      final title=List<String>.filled(size,'甲').join();
      const goal='明天九点提醒我带资料';
      final task=WorkHostActions(db,'a','t',WorkHostActions.requested(goal),GenerationCancellationToken(),goal:goal);
      final tomorrow=DateTime.now().add(const Duration(days:1));
      final stamp=tomorrow.toIso8601String().substring(0,10);
      final answer=await task.execute({'action':'remind','text':title,'local_time':'${stamp}T09:00'});
      final original=(await store.load()).singleWhere((e)=>e.id==answer['id']);
      final due=DateTime.fromMillisecondsSinceEpoch(event['scheduledAt'] as int);
      final row=CalendarReminder(id:original.id,title:original.title,year:due.year,month:due.month,
       day:due.day,hour:due.hour,minute:due.minute,yearly:false);
      await store.save([row]);
      event['id']=row.id;
      event['occurrence']='${row.id}:${due.millisecondsSinceEpoch}';
      event['title']=row.title.substring(0,80);
      var calls=0;
      await CalendarReminderFollowup(db,generator:(messages,current,id) async{
        calls++;
        return (text:'要带资料了。',model:'test');
      }).deliverOne();
      print('AUD4 remedy requested=$size saved=${row.title.length} mirror=${event["title"].toString().length} final=${event["delivery"]} calls=$calls posted=$notifications');
    });
  }
  test('WAIT ends only this reminder body across repeated wakes', () async {
    var calls = 0;
    final followup = CalendarReminderFollowup(db, generator: (_, __, ___) async {
      calls++;
      return (text:'<emotion>正常</emotion>WAIT',model:'fixture');
    });
    for (var i = 0; i < 4; i++) { await followup.deliverOne(); }
    expect(calls, 1);
    expect(event['delivery'], 'cancelled');
    expect(notifications, 0);
  });

  test('temporary failures survive a restart and only retry when due', () async {
    var calls = 0;
    var clock = DateTime.now();
    CalendarReminderFollowup worker() => CalendarReminderFollowup(db,now:()=>clock,
        generator: (_, __, ___) async {
          calls++;
          return calls < 3 ? null : (text:'现在出发',model:'fixture');
        });
    await worker().deliverOne(); await worker().deliverOne();
    expect(calls,1);
    clock = clock.add(const Duration(minutes:1));
    await worker().deliverOne(); await worker().deliverOne();
    expect(calls,2);
    clock = clock.add(const Duration(minutes:5));
    await worker().deliverOne(); await worker().deliverOne();
    expect(calls,3); expect(notifications,1);
  });
  test('reminder uses provider output budget and diagnoses length before fallback', () async {
    FlutterSecureStorage.setMockInitialValues({'deepseek_api_key': 'test-deepseek'});
    await SecureConfig.instance.writeChatProvider(ChatApiProvider.aiWangYouGemini);
    await SecureConfig.instance.writeAiWangYouApiKey('test-final');
    await SecureConfig.instance.writeAiWangYouEndpoint('https://writer.invalid/v1/chat/completions');
    var calls = 0;
    await CalendarReminderFollowup(db, clientFactory: (abort) => DeepSeekClient(
      abortWhen: abort,
      streamClientFactory: () => MockClient((request) async {
        calls++;
        final body = jsonDecode(request.body) as Map;
        expect(body.containsKey('max_tokens'), false);
        final second = request.url.host == 'writer.invalid';
        return http.Response(
          'data: ${jsonEncode({'choices': [{'delta': {'content': second ? '「该' : '该出发啦。'}, 'finish_reason': second ? 'length' : 'stop'}]})}\n\n'
          'data: [DONE]\n\n', 200,
          headers: {'content-type': 'text/event-stream; charset=utf-8'});
      }),
    )).deliverOne();
    expect(calls, 2);
    expect(await db.getSetting('calendar_last_final_provider_notice'), contains('达到输出上限'));
    expect((await db.messageById('calendar-reminder:${event['occurrence']}'))!.content, '该出发啦。');
    expect(notifications, 1);
  });

  test('reminder persists emotion separately and displays clean dialogue everywhere', () async {
    await CalendarReminderFollowup(db, generator: (messages, current, id) async =>
      (text: '<emotion>正常</emotion>你的出发时间到了。', model: 'test')).deliverOne();
    final message = (await db.messageById('calendar-reminder:${event['occurrence']}'))!;
    expect(message.content, '你的出发时间到了。');
    expect(message.emotionLabel, '正常');
    expect(message.emotionRawTag, '正常');
    expect(message.segments.map((s) => s.text).join(), isNot(contains('<emotion>')));
    expect(lastNotification['body'], '你的出发时间到了。');
    expect(notifications, 1);
  });
  test('an emotion envelope without dialogue does not commit or notify', () async {
    await CalendarReminderFollowup(db, generator: (messages, current, id) async =>
      (text: '<emotion>正常</emotion>', model: 'test')).deliverOne();
    expect(await db.messageById('calendar-reminder:${event['occurrence']}'), isNull);
    expect(notifications, 0);
  });
  test('quick confirmation preserves the one in-flight reminder and does not force another turn',() async {
    final started=Completer<void>();final result=Completer<({String text,String model})?>();var requests=0;
    final followup=CalendarReminderFollowup(db,generator:(messages,current,id) async {
      requests++;started.complete();return result.future;
    });
    final running=followup.deliverOne();await started.future.timeout(const Duration(seconds:20));
    finishEvent('confirmed');
    result.complete((text:'你的出发时间到了。',model:'test'));await running;
    expect((await db.messageById('calendar-reminder:${event['occurrence']}'))?.content,'你的出发时间到了。');
    expect(event['delivery'],'delivered');expect(notifications,1);
    await followup.deliverOne();expect(requests,1);
    for(final mode in PromptGenerationMode.values) {
      final prompt=await PromptBuilder(db).buildChatPrompt(latestUserText:'',recent:const [],
          desire:await db.loadDesire(),thoughts:const [],mode:mode);
      expect(prompt.messages.map((m)=>m['content']).join('\n'),contains('已确认收到'));
    }
  });
  test('a sent user message cancels a stalled generation and its late notification',() async {
    final started=Completer<void>();final result=Completer<({String text,String model})?>();
    late Future<bool> Function() current;
    final running=CalendarReminderFollowup(db,generator:(messages,check,id) async {
      current=check;started.complete();return result.future;
    }).deliverOne();await started.future.timeout(const Duration(seconds:20));
    await db.insertMessage(ChatMessage(id:'user',role:'user',content:'知道啦，我这就去',createdAt:DateTime.now()));
    expect(await current(),isFalse);
    result.complete((text:'旧提醒',model:'test'));await running;
    expect(await db.messageById('calendar-reminder:${event['occurrence']}'),isNull);
    expect(event['delivery'],'cancelled');expect(notifications,0);
  });
  test('editing the schedule cancels an in-flight result at its durable fence',() async {
    final started=Completer<void>();final result=Completer<({String text,String model})?>();
    final running=CalendarReminderFollowup(db,generator:(messages,current,id) async {
      started.complete();return result.future;
    }).deliverOne();await started.future.timeout(const Duration(seconds:20));
    await CalendarReminderStore(db).save(const []);
    result.complete((text:'旧提醒',model:'test'));await running;
    expect(await db.messageById('calendar-reminder:${event['occurrence']}'),isNull);expect(notifications,0);
  });
  test('timeout is a fact, not another forced reply; a late initial reminder is allowed',() async {
    finishEvent('timed_out');var requests=0;
    final followup=CalendarReminderFollowup(db,generator:(messages,current,id) async {
      requests++;expect(messages.map((m)=>m['content']).join('\n'),contains('超时未确认'));
      return (text:'出发的安排现在还来得及吗？',model:'test');
    });
    await followup.deliverOne();await followup.deliverOne();expect(requests,1);
    final state=await CalendarReminderStateStore.read(await db.database);
    expect(state.prompt(DateTime.now()),contains('不推断没听见'));
  });
  test('ordinary proactive commit waits through ringing and ten minutes after stop without quota writes',() async {
    final now=DateTime.now();
    expect(await db.commitProactiveMessageIfCurrent(message:reply('during',now),evaluationStartedAt:now),
      'calendar_reminder_quiet');
    finishEvent('confirmed');final stopped=DateTime.fromMillisecondsSinceEpoch(event['stoppedAt'] as int);
    expect(await db.commitProactiveMessageIfCurrent(message:reply('after',now),evaluationStartedAt:now,
      deliveryAt:stopped.add(const Duration(minutes:9,seconds:59)),proactiveTriggerReason:'ordinary'),
      'calendar_reminder_quiet');
    expect((await (await db.database).query('proactive_history')),isEmpty);
    expect(await db.commitProactiveMessageIfCurrent(message:reply('ready',now),evaluationStartedAt:now,
      deliveryAt:stopped.add(const Duration(minutes:10))),isNull);
    expect(await db.commitProactiveMessageIfCurrent(message:reply('game',now),evaluationStartedAt:now,
      proactiveGameShare:true),isNull);
  });
  test('transaction rejects a user message sent after the reminder preflight check',() async {
    expect(await db.tryAcquireLocalLease('calendar_reminder_followup_lease_until'),isTrue);
    final fence=(await db.captureBrainWorkFence(leaseKey:'calendar_reminder_followup_lease_until'))!;
    await db.insertMessage(ChatMessage(id:'user-atomic',role:'user',content:'已经出发',createdAt:DateTime.now()));
    expect(await db.insertBackgroundMessage(reply('late',DateTime.now()),fence,
      reminderStartedAt:start.millisecondsSinceEpoch,reminderOccurrence:event['occurrence'] as String),isFalse);
    expect(await db.messageById('late'),isNull);
  });
  test('stale native snapshot cannot replace a newer confirmation or a restored identity',() async {
    finishEvent('confirmed');await CalendarReminderStateStore.read(await db.database);
    snapshot['sequence']=1;event['status']='ringing';
    expect((await CalendarReminderStateStore.read(await db.database)).records.single.status,'confirmed');
    // The restore coordinator supplies a fresh runtime epoch to importAll.
    // Bare importAll intentionally preserves exported identity for low-level use.
    final backup=await db.exportAll();await db.importAll(backup,
        runtimeSettingOverrides: {'runtime_state_epoch_v1':'restored-epoch'});
    expect(await CalendarReminderStateStore.revision(await db.database),isNot(snapshot['revision']));
    expect((await CalendarReminderStateStore.read(await db.database)).records,isEmpty);
  });
  test('unchanged cancellation polls do not rewrite the durable context cache',() async {
    final sql=await db.database;
    await sql.execute('CREATE TABLE reminder_cache_writes (value INTEGER)');
    await sql.execute('''CREATE TRIGGER reminder_cache_write AFTER INSERT ON settings
      WHEN NEW.key = 'calendar_reminder_runtime_v2'
      BEGIN INSERT INTO reminder_cache_writes VALUES (1); END''');
    await CalendarReminderStateStore.read(sql);
    for(var i=0;i<4;i++) { await CalendarReminderStateStore.read(sql); }
    expect((await sql.query('reminder_cache_writes')).length,1);
    finishEvent('confirmed');
    final state=await CalendarReminderStateStore.read(sql);
    expect(state.records.single.status,'confirmed');
    expect((await sql.query('reminder_cache_writes')).length,2);
  });
}
