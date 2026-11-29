import 'dart:convert';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/brain_work_fence.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/features/lens/lens_session.dart';
import 'package:ai_companion_localfirst/features/lens/lens_entry.dart';
import 'package:ai_companion_localfirst/core/wishes/companion_wish.dart';
import 'package:ai_companion_localfirst/core/wishes/wish_engine.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  test('only saved lens text becomes attributable, recallable shared experience', () async {
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    final session = LensSession();
    await session.memory.bind(db);
    session.remember(const LensTurn('', '一面白墙', ''));
    expect(session.memory.hasMaterial, false);
    await session.memory.save(db, travel:true);
    final handle = await db.database;
    Future<List<Map<String,Object?>>> stored()=>handle.query('memory_items', where:'source = ?',whereArgs:['lens']);
    expect(await stored(),isEmpty);
    session.remember(const LensTurn('', '镜头掠过一株紫藤', '紫藤开得真好。',keep:true));
    final start = DateTime.now().subtract(const Duration(hours:1));
    CompanionWish flower(String criterion) => CompanionWish(id:'flowers',goal:'想看看紫藤花',
      reason:'',route:'user',criterion:criterion,completionKind:'user_photo',createdAt:start,updatedAt:start);
    final see = flower('让我看看紫藤花'), photo = flower('拍一张紫藤花的照片给我');
    final engine = WishEngine(db);
    Future<List<WishEvidence>> scenes() async =>
      (await engine.collect(DateTime.now(),wishes:[see])).where((e)=>e.kind=='lens_observation').toList();
    expect(await stored(),isEmpty);
    expect(await scenes(),isEmpty);
    session.remember(const LensTurn('不要记住门牌号','门牌号是123','好',keep:true));
    await session.memory.save(db,travel:true);
    await session.memory.save(db,travel:true);
    final row=(await stored()).single;
    final scene = (await scenes()).single;
    final result = {'id':see.id,'state':'completed','confidence':.99,'observed':true,'same_target':true,
      'visual_suffices':true,'evidence_id':scene.id,'quote':scene.vision};
    CompanionWish check(CompanionWish w) => WishPolicy.apply(wishes:[w],evidence:[scene],
      catalogIds:{},canGenerate:false,now:DateTime.now(),payload:{'updates':[result]}).single;
    expect(check(see).state,'completed');
    expect(check(photo).active,isTrue);
    expect(scene.text,isNot(contains('门牌')));
    final denied = LensSession()..remember(const LensTurn('', '门牌号是123','我看到了',keep:true))
        ..remember(const LensTurn('刚才那段别记','门牌号是123','好',keep:true));
    expect(denied.memory.hasMaterial,isFalse);
    expect(row['content'],contains('镜头'));
    final source=jsonDecode(row['source_context_json'] as String);
    expect(source['mode'],'travel');
    expect(source['当时镜头'],contains('紫藤'));
    expect(source.containsKey('用户原话'),false);
    expect(await db.recentMessages(limit:4),isEmpty);
    expect((await db.relevantMemories('紫藤',limit:4,recordRecall:false)).map((m)=>m.id),contains(row['id']));
  });

  test('recent conversation and old memories are separate from present scene; reset fences saved writes',() async {
    final db=await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    final now=DateTime.now();
    await db.insertMessage(ChatMessage(id:'plant',role:'user',content:'等下带你看紫藤',createdAt:now.subtract(const Duration(minutes:2))));
    await db.insertMemory(kind:'shared_experience',content:'曾聊过紫藤花架',importance:.75);
    final session=LensSession();
    final background=await session.memory.background(db,'还记得紫藤花架吗');
    expect(jsonEncode(background),contains('等下带你看紫藤'));
    expect(jsonEncode(background),contains('曾聊过紫藤花架'));
    expect(session.prompt('',glance:true,background:background),isNot(contains('紫藤')));
    for (var i = 0; i < 3; i++) {
      session.remember(const LensTurn('', '路面', ''));
    }
    expect(await session.memory.background(db, ''), isEmpty);
    final identity = await session.memory.identity(db);
    expect(identity, contains('小鲸鱼'));
    expect(identity, isNot(contains('当前试穿')));
    session.remember(const LensTurn('记住这株', '紫藤', '看到了'));
    await db.setSetting('conversation_context_reset_at',DateTime.now().millisecondsSinceEpoch.toString());
    await expectLater(session.memory.save(db,travel:false),throwsA(isA<BrainWorkInvalidated>()));
    expect(await (await db.database).query('memory_items',where:'source = ?',whereArgs:['lens']),isEmpty);
    expect(jsonEncode(await LensSession().memory.background(db,'')),isNot(contains('等下带你看紫藤')));
  });

  testWidgets('entry radio selection is local until the start button is pressed',(tester) async {
    final starts=<bool>[];
    await tester.pumpWidget(MaterialApp(home:LensEntry(onStart:(travel) async {starts.add(travel);})));
    expect(find.text('想怎么一起看？'),findsOneWidget);
    await tester.tap(find.text('随行'));await tester.pump();
    expect(starts,isEmpty);
    await tester.ensureVisible(find.text('开始随行'));
    await tester.tap(find.text('开始随行'));await tester.pump();
    expect(starts,[true]);
    await tester.pumpWidget(const SizedBox());
  });
}
