import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/ai/model_profile.dart';
import 'package:ai_companion_localfirst/core/ai/qq_vision_observation.dart';
import 'package:ai_companion_localfirst/core/ai/qwen_vision_client.dart';
import 'package:ai_companion_localfirst/core/ai/vision_result.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/qq/qq_message_material.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_archive_reader.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_store.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_vision.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_vision_review.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Secure extends SecureConfig {
  _Secure() : super.forTesting(const FlutterSecureStorage());
  @override Future<String?> readApiKey() async => 'fixture';
  @override Future<String> readEndpoint() async => 'https://fixture.invalid/chat';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  Map<String, Object?> row(int seq, {int count = 1, String text = '', bool at = false,
      String reply = '', String cid = 'a'}) => {
    'seq': seq, 'platform_id': 'p$seq', 'conversation_id':cid,
    'content':text, 'mentioned': at ? 1 : 0, 'reply_to':reply,
    'observed_at': 100, 'received_at': 100, 'accepted_identity':'one',
    'accepted_policy':'policy',
    'context_meta': QqMessageMaterial(imageOrigins: List.filled(count,'outer')).encode(),
  };
  test('reserve exact image and fill remaining slots in chronological order', () {
    final review = QqVisionReview();
    final selected = review.selectBatch([
      row(1,count:4), row(2,count:6,text:'第五张图上写了什么？',at:true), row(3),
    ], {1:[0,1,2,3], 2:[0,1,2,3,4,5], 3:[0]}, 110, 0);
    expect(selected.keys, unorderedEquals([(1,0),(1,1),(1,2),(2,4)]));
    expect(selected[(2,4)], '第五张图上写了什么？');
  });
  test('quote uses only the matching original and never a different group', () {
    final review = QqVisionReview();
    final sender = row(2, count:2);
    review.remember(sender, ['a','b'], 110, group:true);
    for (final cid in ['a','b']) {
      final request = row(3,count:0,reply:'p2',text:'第二张的文字是什么？',cid:cid);
      final selected = review.selectBatch([row(1,count:4), sender, request],
          {1:[0,1,2,3], 2:[0,1]}, 110, 0);
      expect(selected.length,4);
      expect(selected.containsKey((2,1)), cid == 'a');
    }
  });
  test('followup shares the budget and does not consume a second slot in the same batch', () {
    final review = QqVisionReview();
    for (final seq in [1,2]) {
      final selected = review.selectBatch([row(2,count:5)], {2:[0,1,2,3,4]},
          110, 0, followup:(seq,3), question:'第四张的文字是什么？');
      expect(selected.length, seq == 1 ? 3 : 4);
      if (seq == 2) expect(selected[(2,3)],'第四张的文字是什么？');
    }
  });
  for (final size in [300,1800,3000,4800]) {
    test('reread keeps valid cache, last line and uncertainty with $size characters', () {
      final review = QqVisionReview();
      final value = QqVisionObservationData.encode({
        'summary':'路线图', 'visible_text':'起点\n${'甲' * size}\n终点在蓝钟路',
        'uncertainty':'门牌模糊', 'text_complete':false,
      });
      review.record('fixture',value);
      final stored = review.cached('fixture')!;
      expect(stored,value);
      expect(QqVisionObservationData.decode(stored)!['visible_text'], endsWith('蓝钟路'));
      final output = QqVisionReview.reviewInput(stored,'最后一行是什么路？');
      expect(output.length,lessThanOrEqualTo(1600));
      for (final word in ['起点','蓝钟路','门牌模糊','未确认完整']) {
        expect(output,contains(word));
      }
    });
  }
  test('reread with explicit line and quoted phrase retains the selected evidence', () {
    final value = QqVisionObservationData.encode({
      'summary':'表格', 'visible_text':'${'甲' * 820}\n证据片段\n${'乙' * 2000}\n结论',
      'text_complete':true,
    });
    for (final question in ['第2行写了什么？','“证据”旁边写着什么？']) {
      final output = QqVisionReview.reviewInput(value,question);
      expect(output.length,lessThanOrEqualTo(1600));
      expect(output,contains('证据片段'));
      expect(output,contains('结论'));
    }
  });
  test('archive material and images agree on one-based numbers without changing storage',() async {
    final db=await AppDatabase.createForTesting(databaseFactoryFfi);
    try {
      final store=QqStore(db);
      final cid=QqStore.conversationId('fixture444','group','one');
      final fence=await store.capture(conversationId:cid);
      const meta=QqMessageMaterial(kind:'embedded', imageOrigins:['outer','material'],
          parts:[{'text':'转发','index':'z','image_ordinals':[1]}]);
      final seq=(await store.append(fence:fence,scope:'fixture444',kind:'group',target:'one',
          platformId:'image',sender:'peer',text:'看看',contextMeta:meta.encode(),
          observedAt:100,receivedAt:100,images:2))!;
      final sql=await db.database;
      final original=(await sql.query('qq_archive',where:'seq=?',whereArgs:[seq])).single;
      final page=jsonDecode(await QqArchiveReader(sql).render(original)) as Map;
      expect((page['images'] as List).map((i)=>i['number']),[1,2]);
      expect((page['materials'] as List).single['image_ordinals'],[2]);
      final images = await store.images(seq);
      expect(images.map((i)=>i['ordinal']),[0,1]);
      final observation = QqVisionObservationData.encode({
        'summary':'截图', 'visible_text':'${'字' * 3000}终点蓝钟路',
        'uncertainty':'门牌模糊', 'text_complete':false,
      });
      await store.observation(fence,images.first['id'] as String,'viewed',observation,'fixture');
      final context = await QqArchiveReader(sql).groupContext(cid, through:seq,
          imageQuestions:{(seq,0):'最后一行是什么路？'});
      expect(context,contains('终点蓝钟路'));
      expect(context,contains('门牌模糊'));
      expect((await store.images(seq)).first['description'],observation);
      final night = QqVisionReview.reviewInput(observation,'',limit:1000);
      expect(night.length,lessThanOrEqualTo(1000));
      expect(night,contains('终点蓝钟路'));
      expect(night,contains('门牌模糊'));
    } finally {await db.closeForTesting();}
  });
  for (final scenario in ['length','content_filter','typed_length','typed_filter','timeout']) {
    test('QQ direct unchanged retries are limited to recoverable failures: $scenario',() async {
      FlutterSecureStorage.setMockInitialValues({});
      const paths=MethodChannel('plugins.flutter.io/path_provider');
      final temp=await Directory.systemTemp.createTemp('qq-r15-');
      final messenger=TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(paths,(call)async=>temp.path);
      final still=base64Decode('iVBORw0KGgoAAAANSUhEUgAAACAAAAAYCAIAAAAUMWhjAAAAJElEQVR4nGP8z0BbwERj80ctGLVg1IJRC0YtGLVg1IJRC6gEAPHIAS8Wxt4fAAAAAElFTkSuQmCC');
      var calls=0;
      final vision=QqVision(_Secure(),
        downloader: MockClient((_) async=>http.Response.bytes(still,200)),
        fallbackFactory:()=>QwenVisionClient(qqObservation:true, client:MockClient((_) async {
          calls++;
          if (scenario=='timeout') throw const SocketException('temporary');
          if (scenario=='typed_length') throw VisionIssue.length;
          if (scenario=='typed_filter') throw VisionIssue.filtered;
          return http.Response(jsonEncode({'choices':[{'finish_reason':scenario,
              'message':{'content':'partial'}}]}),200);
        })));
      try {
        await expectLater(vision.observe('https://fixture.invalid/picture.png',
            firstModel:DeepSeekModelProfile.flash,firstChannel:true,fallback:false,
            retryTransient:true,current:()async=>true),throwsA(anything));
        expect(calls, scenario=='timeout' ? 2 : 1);
      } finally {
        vision.close();
        messenger.setMockMethodCallHandler(paths,null);
        if (await temp.exists()) await temp.delete(recursive:true);
      }
    });
  }
}
