import 'package:ai_companion_localfirst/core/memory/experience_source_policy.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_notebook.dart';
import 'dart:convert';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_keepsakes.dart';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_identity.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_outbox.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_stories.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/dsh_events.dart';

class _Outbox extends IslandOutbox {
  final drafts = <String>[];

  @override
  Future<IslandDeliveryText?> compose({
    required AppDatabase db,
    required String lane,
    required String draft,
    required bool attached,
    required Future<bool> Function() cancelled,
    IslandIdentity self = IslandIdentity.empty,
    bool Function(String)? accepts,
  }) async {
    expect(lane, 'fishbowl_event_share');
    expect(attached, isFalse);
    expect(accepts?.call(draft), isTrue);
    drafts.add(draft);
    return (model: 'test', text: draft);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const channel = MethodChannel('ai_companion/system');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late AppDatabase app;
  late Database local;
  late IslandStories stories;
  late IslandService service;
  late List<Map<String, Object?>> events;
  late Map<String, Object?> transcript;
  final requests = <String>[];
  late _Outbox outbox;
  late DateTime now;
  late Map<String, dynamic> decision;
  final prompts = <Map>[];
  Future<void> Function()? duringDecision;

  setUp(() async {
    messenger.setMockMethodCallHandler(channel,
        (call) async => call.method == 'runtimeProcessEpoch' ? 'islandQuality' : null);
    FlutterSecureStorage.setMockInitialValues({});
    prompts.clear();
    duringDecision = null;
    app = await AppDatabase.createForTesting(databaseFactoryFfi);
    local = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 13,
        onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    now = DateTime.now();
    final store = IslandStore(open: () async => local);
    await store.save('fish1', {'id': 'fish1'}, now);
    await store.setEnabled('fish1', true);
    await store.autonomy('fish1', true);
    outbox = _Outbox();
    events = [];
    transcript = {};
    requests.clear();
    service = IslandService(
      store: store,
      clock: () => now,
      dshTransport: DshTestTransport(),
      client: IslandClient(open: () => MockClient((request) async {
        final path = request.url.pathSegments.last;
        requests.add(path);
        expect(request.method, 'GET');
        final page = path == 'events' ? {'items': events, 'next': 'after_1'} : transcript;
        return http.Response.bytes(utf8.encode(jsonEncode(page)), 200);
      })),
      readCredential: () async =>
          jsonEncode({'id': 'fish1', 'nonce': 'n', 'token': 'fbo_fixture'}),
      writeCredential: (_) async {},
      eraseCredential: () async {},
      decide: ({
        required messages, required lane, required cancelled,
        window, fixedHigh = false,
      }) async {
        expect(lane, 'fishbowl_event_share');
        prompts.add(jsonDecode(messages.last['content'] as String) as Map);
        await duringDecision?.call();
        return decision;
      },
    );
    stories = IslandStories(app, service: service, outbox: outbox);
    decision = {'share': true, 'rich': false, 'text': '碰见她时，她竟然把最后一盏灯留给我了。'};
  });
  tearDown(() async {
    await app.closeForTesting();
    await local.close();
    messenger.setMockMethodCallHandler(channel, null);
  });

  Future<void> add(String id, String detail, {String kind = 'visit',
      int minutes = 0, bool sent = false, String? album}) async {
    final at = now.subtract(Duration(minutes: minutes)).millisecondsSinceEpoch;
    await local.insert('island_stories', {
      'fish': 'fish1', 'rid': id, 'at': at, 'kind': kind, 'detail': detail,
      if (sent) 'shared': at,
    });
    if (album != null) {
      await local.insert('island_album_inbox', {
        'fish': 'fish1', 'rid': id, 'at': at, 'oid': 'order', 'identity_hash': 'hash',
        'album': album,
      });
    }
  }

  Future<int> shared(String id) async =>
      (await local.query('island_stories', where: 'rid=?', whereArgs: [id])).single['shared'] as int;

  Future<String?> deliver(IslandStory ticket) async {
    final fence = (await app.captureBrainWorkFence())!;
    return (await stories.share(ticket, now, fence))?.id;
  }


  for (final choice in ['real','short','no','empty','legacy','cancel','edit','wrongSpeech','synonym','copied','rebound']) {
    test('AUD6 recall selection $choice',() async {
      await add('b6','与蓝胖子在海边偶遇，他把最后一盏灯送给我了。');
      final sql=await app.database;
      const key='fishbowl:fish1:b6';
      decision['thought']='最后一盏灯也太暖了';
      decision['remember']=choice!='short';
      if(choice=='no') decision['share']=false;
      if(choice=='empty') decision['thought']='';
      if(choice=='legacy') {decision.remove('thought'); decision.remove('remember');}
      if(choice=='wrongSpeech') decision['text']='我跟蓝胖子说了最后一盏灯的故事。';
      if(choice=='synonym') decision['text']='我当场告诉蓝胖子最后一盏灯的故事，他竟然笑了。';
      if(choice=='copied') decision['text']='蓝胖子在海边送了我一盏灯，绿豆又送了我一艘绿色潜艇。';
      if(choice=='cancel') duringDecision=()async{await service.store.setEnabled('fish1',false);};
      final ticket=await stories.offer(now);
      final result=ticket==null ? null : await deliver(ticket);
      final stored=(await local.query('island_stories',where:"rid='b6'")).firstOrNull?['shared'] as int? ?? 0;
      final fresh=await stories.offer(now);
      final raw=(await sql.query('island_keepsakes')).length;
      if(choice=='edit') await sql.update('messages',{'content':'新内容'},where:'id=?',whereArgs:[key]);
      final policy=await ExperienceSourcePolicy.allows(sql,key,activeFish:()async=>choice=='rebound'?'fish2':'fish1');
      final note=await IslandNotebook.prompt(app,'岛上最近遇到什么好玩的？',now,service:service);
      final history=await IslandNotebook.prompt(app,'查一下鱼缸岛的记录',now,service:service);
      final memory=(await sql.query('memory_items',where:"source GLOB 'fishbowl:*'")).length;
      print('AUD6 recall choice=$choice delivered=${result!=null} state=${stored.sign} next=${fresh!=null} keep=$raw policy=$policy note=${note.isNotEmpty} history=${history.isNotEmpty} general=$memory extra=${note.contains("潜艇")}');
    });
  }
  for(final mode in ['same','different','editBody','oldArchive','only','long','masked','off']) {
    test('AUD6 recall history $mode',() async {
      final sql=await app.database;
      now=DateTime.parse('2026-12-19T12:00:00+08:00');
      final stamp=now.subtract(const Duration(minutes:10));
      if(mode!='only' && mode!='oldArchive'){
        const id='fishbowl:fish1:orig';
        final quote=mode=='long' ? '和蓝胖子在海边看灯。'+'海风吹过。'*50+'绿豆送了蓝星吊坠。'
          :mode=='masked'?'和蓝胖子鱼在海边看灯。':'和蓝胖子在海边看灯。';
        await app.insertMessage(ChatMessage(id:id,role:'assistant',content:quote,
            createdAt:stamp,isProactive:true,proactiveIntent:'social_share'));
        await IslandKeepsakes.add(sql,'fish1',id,stamp.millisecondsSinceEpoch);
      }
      await add('raw','和蓝胖子在书店找到了紫色小纸船。',minutes:mode=='different'?11:10);
      if(mode=='oldArchive')await app.setSetting('island_archive_floor_v1',now.millisecondsSinceEpoch.toString());
      if(mode=='editBody')await sql.update('messages',{'content':'新内容'},where:'id=?',whereArgs:['fishbowl:fish1:orig']);
      if(mode=='off')await service.store.setEnabled('fish1',false);
      Future<String> ask(String q)=>IslandNotebook.prompt(app,q,now,service:service);
      final request=await ask('今天在岛上和蓝胖子聊了什么？');
      final date=await ask('12月19日岛上见过蓝胖子吗？');
      final all=await ask('查一下鱼缸岛的记录');
      final person=await ask('岛上之前遇到绿豆了吗？');
      final specific=await ask('鱼缸岛查查蓝胖子的记录');
      final surprise=await ask('今天在岛上遇到谁了？不用帮我查记录。');
      final generic=await ask('最近岛上有什么趣事？');
      print('AUD6 recall hist=$mode raw=${request.contains("纸船")} note=${request.contains("看灯")} dateRaw=${date.contains("纸船")} allRaw=${all.contains("纸船")} specific=${specific.contains("纸船")} targetFound=${person.isNotEmpty}/${person.contains("绿豆")} denied=${surprise.isNotEmpty} genericRaw=${generic.contains("纸船")}');
    });
  }
  test('AUD6 recall pointers', () async {
    final sql=await app.database;
    for (final (i,name) in ['星宁','蓝胖子','绿豆','秋天','橘子'].indexed){
      final t=now.subtract(Duration(minutes:11-i));
      final id='fishbowl:fish1:piece$i';
      await app.insertMessage(ChatMessage(id:id,role:'assistant',content:'和$name在书店看灯。标记$i',
          createdAt:t,isProactive:true,proactiveIntent:'social_share'));
      await IslandKeepsakes.add(sql,'fish1',id,t.millisecondsSinceEpoch);
    }
    for(final q in ['后来呢','她呢','你们后来聊了什么？','星宁后来怎么样了？','昨天在群里聊了什么？','你今天在游戏厅干什么了？','这道题做得怎么样？','你觉得这条裙子怎么样？','普通聊天','别查岛上的记录','别再查岛上的记录','不用回忆鱼缸岛的经历']){
      final result=await IslandNotebook.prompt(app,q,now,service:service,recent:const ['fishbowl:fish1:piece0']);
      print('AUD6 recall pointer=$q visible=${result.isNotEmpty} anchor=${result.contains("星宁")} other=${result.contains("橘子")}');
    }
  });

  test('one comparison, distinct facts and selection owns the correct receipt', () async {
    await add('older', '她竟然把最后一盏灯留给我了。', minutes: 54);
    await add('copy', '她竟然把最后一盏灯留给我了。', minutes: 55);
    await add('missing', '早已过期', minutes: 361);
    await add('latest', '站着聊了一会儿，说起住处、午饭和新店。');
    await add('printed', '旧照洗出来了。', kind: 'media', minutes: 20, album: 'private_album_id');
    final ticket = (await stories.offer(now))!;
    expect(ticket.row['rid'], 'older');
    expect(prompts, isEmpty);
    decision['pick'] = 1;
    expect(await deliver(ticket), 'fishbowl:fish1:older');
    final payload = prompts.single;
    final facts = payload['候选经历'] as List;
    expect(facts, hasLength(3));
    expect(facts[1]['随附图片'], isTrue);
    expect(facts[0]['随附图片'], isFalse);
    expect(facts[0]['岛上事实'], contains('灯'));
    expect(jsonEncode(payload), isNot(contains('private_album_id')));
    expect(jsonEncode(payload), isNot(contains('早已过期')));
    expect(outbox.drafts, [decision['text']]);
    expect(await shared('older'), isPositive);
    for (final id in ['latest', 'copy', 'printed']) {
      expect(await shared(id), 0);
    }
  });

  test('soft greetings and lists cannot pass just by declaring rich', () async {
    const list = '今天碰见苗苗，站着聊了一会儿，聊到住处、午饭和新店。';
    await add('light', list);
    decision = {'share': true, 'rich': true, 'text': list};
    expect(await deliver((await stories.offer(now))!), isNull);
    expect(await shared('light'), -1);
    expect(outbox.drafts, isEmpty);
  });

  test('another encounter needs a stronger reason, newly interesting one passes', () async {
    await add('recent', '昨天比赛的结果出来了。', minutes: 10, sent: true);
    await add('ordinary', '逛了一趟书店。');
    expect(await deliver((await stories.offer(now))!), isNull);
    expect(prompts.single['近期同类'], isTrue);
    await add('new', '她竟然把最后一盏灯留给我了。');
    decision['rich'] = true;
    expect(await deliver((await stories.offer(now))!), 'fishbowl:fish1:new');
    expect(outbox.drafts, hasLength(1));
  });

  for (final invalid in [null, 0, '2', 3]) {
    test('no implicit fallback on ambiguous or invalid pick $invalid', () async {
      await add('a', '约好一起去看海。');
      await add('b', '她送给我一枚贝壳。', minutes: 7);
      if (invalid != null) decision['pick'] = invalid;
      expect(await deliver((await stories.offer(now))!), isNull);
      expect(await shared('a'), 0);
      expect(await shared('b'), 0);
      expect(outbox.drafts, isEmpty);
    });
  }

  test('if the chosen row changes, never deliver from a sibling', () async {
    await add('a', '没想到她也喜欢这盏灯。');
    await add('b', '她竟然把最后一盏灯留给我了。', minutes: 6);
    decision['pick'] = 2;
    duringDecision = () async {
      await local.update('island_stories', {'detail': '另一个故事。'},
          where: 'rid=?', whereArgs: ['b']);
    };
    expect(await deliver((await stories.offer(now))!), isNull);
    expect(await shared('a'), 0);
    expect(await shared('b'), 0);
    expect(outbox.drafts, isEmpty);
    expect(prompts, hasLength(1));
  });

  test('a changed photograph cannot be silently substituted', () async {
    await add('a', '合影洗出来了。', kind: 'media', album: 'before');
    await add('b', '约好一起去看海。');
    decision['pick'] = 1;
    duringDecision = () async {
      await local.update('island_album_inbox', {'album': 'after'});
    };
    expect(await deliver((await stories.offer(now))!), isNull);
    expect(await shared('a'), 0);
    expect(await shared('b'), 0);
    expect(outbox.drafts, isEmpty);
  });

  const own = '我竟然给每朵浪花都取了名字。';
  Future<IslandStory> syncVisit({bool archive = false, bool isPrivate = false}) async {
    final visit = {
      'state': 'done', 'place': 'isle', 'visit_id': 'v_1',
      'with': {'fish_id': 'other', 'name': '同伴'},
      'summary': '在海边散步。',
      if (isPrivate) 'private': true,
    };
    const dialogue = [
      {'fish_id': 'other', 'text': '我竟然在这里碰见了你。'},
      {'fish_id': 'fish1', 'text': '我的密码竟然被猜中了。'},
      {'fish_id': 'fish1', 'private': true, 'text': '我竟然睡了整整半天。'},
      {'fish_id': 'fish1', 'deleted': true, 'text': '我竟然忘记带书出门。'},
      {'fish_id': 'fish1', 'text': own},
    ];
    events = [{
      'kind': 'visit', 'id': 1, 'ts': now.millisecondsSinceEpoch ~/ 1000,
      'data': {...visit, if (!archive) 'dialogue': dialogue},
    }];
    transcript = {'visit': visit, 'dialogue': dialogue};
    await service.dshBackground('n', 'sync', cancelled: () async => false);
    return (await stories.offer(now))!;
  }

  for (final archive in [false, true]) {
    test('one confirmed public line, no extra read or stored transcript (archive=$archive)', () async {
      final ticket = await syncVisit(archive: archive);
      final row = ticket.row;
      expect(ticket.fact, isNot(contains(own)));
      expect(await service.visitShareHint(ticket.fish, 'other', ticket.epoch,
          row['rid'] as String, row['at'] as int, ticket.fact), isNull);
      expect(await service.visitShareHint(ticket.fish, ticket.nonce, ticket.epoch + 1,
          row['rid'] as String, row['at'] as int, ticket.fact), isNull);
      decision = {'share': false};
      await deliver(ticket);
      expect(requests, ['events', if (archive) 'v_1']);
      expect(prompts.single['本人公开发言'], own);
      expect(jsonEncode(prompts.single), isNot(matches(RegExp(r'.*(密码|睡了整整|碰见了你|忘记带书).*'))));
      expect(jsonEncode(await local.query('island_stories')), isNot(contains(own)));
    });
  }

  test('a private visit never contributes a line', () async {
    final ticket = await syncVisit(isPrivate: true);
    decision = {'share': false};
    await deliver(ticket);
    expect(prompts.single.containsKey('本人公开发言'), isFalse);
  });

  test('stopping the bound island session drops volatile details', () async {
    final ticket = await syncVisit();
    await service.dshStop();
    decision = {'share': false};
    await deliver(ticket);
    expect(prompts.single.containsKey('本人公开发言'), isFalse);
  });

  test('sensory discovery competes ahead of a receipt or a schedule', () async {
    await add('ordinary','普通合影洗出来了',kind:'media',album:'pic');
    await add('scheduled','约好去吃饭。');
    await add('soup','汤从喉咙暖到肚子里，竟然还是有点咸。',kind:'service',minutes:20);
    final ticket=(await stories.offer(now))!;
    expect(ticket.row['rid'],'soup');
    decision={'share':false};
    expect(await deliver(ticket),isNull);
    expect(await (await app.database).query('island_keepsakes'),isEmpty);
    expect(await (await app.database).query('memory_items',where:"source GLOB 'fishbowl:*'"),isEmpty);
  });

  test('named island query searches past the recent window and never invents a match',() async {
    final db=await app.database;
    for (int i=0;i<100;i++) {
      final at=now.subtract(Duration(minutes:101-i));
      final id='fishbowl:fish1:story$i';
      await app.insertMessage(ChatMessage(id:id,role:'assistant',content:i==0?'和绿豆在港口吹海风':'遇到橘子看灯笼',
          createdAt:at,isProactive:true,proactiveIntent:'social_share'));
      await IslandKeepsakes.add(db,'fish1',id,at.millisecondsSinceEpoch);
    }
    Future<String> ask(String text)=>IslandNotebook.prompt(app,text,now,service:service);
    expect(await ask('岛上之前遇到绿豆了吗？'),contains('海风'));
    expect(await ask('岛上之前遇到小獭了吗？'),isEmpty);
    expect(await ask('最近岛上有什么趣事？'),contains('灯笼'));
  });

  test('dates bind outside whole nicknames and never grant accidental history', () async {
    final sql=await app.database;
    final clock=DateTime.parse('2026-12-19T02:30:00+08:00');
    Future<void> note(String name,int day,{String action='看灯'}) async {
      final time=DateTime.utc(2026,12,day,3);
      final id='fishbowl:fish1:$name$day';
      await app.insertMessage(ChatMessage(id:id,role:'assistant',content:'和${name}$action $day',
          createdAt:time,isProactive:true,proactiveIntent:'social_share'));
      await IslandKeepsakes.add(sql,'fish1',id,time.millisecondsSinceEpoch);
    }
    for(final name in ['日月','朝日','十月的汐','八号']) {await note(name,18);}
    await note('十月的汐',16);
    await note('泡芙酱',18,action:'看灯后去书店');
    await note('蓝胖子',18,action:'去了书店');
    await note('小鹿',18);
    await note('3号',3);
    await note('3号',18);
    Future<String> ask(String q)=>IslandNotebook.prompt(app,q,clock,service:service,
        recent:['fishbowl:fish1:last']);
    for(final name in ['日月','朝日','十月的汐','八号']) {
      expect(await ask('岛上遇到$name了吗？'),contains('和$name看灯'));
    }
    final result=await ask('12月16日岛上见过“十月的汐”吗？');
    expect(result,contains('看灯 16'));
    expect(result,isNot(contains('看灯 18')));
    expect(await ask('昨天和八号聊了什么？'),contains('和八号看灯'));
    expect(await ask('昨天你在岛上和蓝胖子去书店了吗？'),contains('和蓝胖子去了书店 18'));
    expect(await ask('昨天在岛上跟十月的汐做了什么？'),contains('和十月的汐看灯 18'));
    final follow=await ask('昨天跟十月的汐做了什么？');
    expect(follow,contains('和十月的汐看灯 18'));
    expect(follow,isNot(contains('看灯 16')));
    expect(await ask('昨天在岛上和泡芙去书店了吗？'),isEmpty);
    expect(await ask('昨天在岛上和泡芙酱去书店了吗？'),contains('和泡芙酱看灯后去书店 18'));
    expect(await ask('昨天在普通聊天里提到过岛上跟十月的汐做了什么吗？'),isEmpty);
    expect(await ask('3号在岛上见过“3号”吗？'),contains('看灯 3'));
    expect(await ask('查一下岛上泡芙的记录'),isEmpty);
    expect(await ask('昨天在 QQ 群跟泡芙酱聊了什么？'),isEmpty);
    expect(await ask('查一下岛上泡芙酱的记录'),contains('和泡芙酱看灯'));
    expect(await ask('岛上见过小鹿酱吗？'),isEmpty);
    expect(await IslandNotebook.prompt(app,'昨天跟小鹿聊了什么？',clock,service:service),isEmpty);
    expect(await IslandNotebook.prompt(app,'昨天跟小鹿聊了什么？',clock,
        service:service,recent:['fishbowl:other:last']),isEmpty);
    expect(await ask('查一下岛上朝日的记录'),contains('和朝日看灯'));
    expect(await ask('2月30日岛上遇到日月了吗？'),isEmpty);
    expect(await ask('别查岛上的日月'),isEmpty);
    await service.store.setEnabled('fish1',false);
    expect(await ask('岛上遇到十月的汐了吗？'),isEmpty);
  });

  test('only a delivered, personally selected thought is a scoped bookmark', () async {
    await add('light','她竟然把最后一盏灯留给我了。');
    decision['remember']=true;
    decision['thought']='感动，想和你分享';
    final id=await deliver((await stories.offer(now))!);
    final db=await app.database;
    expect(id,isNotNull);
    expect((await db.query('island_keepsakes')).single['message_id'],id);
    expect(await db.query('memory_items',where:"source GLOB 'fishbowl:*'"),isEmpty);
    expect(await IslandNotebook.prompt(app,'晚安，小鲸鱼',now,service:service),isEmpty);
    expect(await IslandNotebook.prompt(app,'岛上最近遇到什么好玩的？',now,service:service),contains('灯'));
    expect(await IslandNotebook.prompt(app,'不用查鱼缸岛的记录',now,service:service),isEmpty);
    final backup=await app.exportAll();
    await app.importAll(backup);
    expect(await db.query('island_keepsakes'),hasLength(1));
    await db.delete('messages',where:'id=?',whereArgs:[id]);
    expect(await db.query('island_keepsakes'),isEmpty);
    await app.importAll(await app.exportAll());
    expect(await db.query('island_keepsakes'),isEmpty);
  });

  test('a passing thought can be shared without making a permanent entry', () async {
    await add('light','她竟然把最后一盏灯留给我了。');
    decision['thought']='意外';
    decision['remember']=false;
    expect(await deliver((await stories.offer(now))!),isNotNull);
    expect(await (await app.database).query('island_keepsakes'),isEmpty);
  });

  test('a cleaned snapshot excludes earlier device stories and empty motives', () async {
    await add('old','她竟然把最后一盏灯留给我了。',minutes:3);
    await app.setSetting('island_archive_floor_v1',
        now.subtract(const Duration(minutes:1)).millisecondsSinceEpoch.toString());
    expect(await stories.offer(now),isNull);
    await add('new','约了明天吃饭。');
    decision['remember']=true;
    decision['thought']='';
    expect(await deliver((await stories.offer(now))!),isNull);
    expect(await (await app.database).query('island_keepsakes'),isEmpty);
    expect(outbox.drafts,isEmpty);
  });
}
