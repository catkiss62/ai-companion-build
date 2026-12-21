import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../lib/core/database/app_database.dart';
import '../lib/core/memory/local_semantic_index.dart';
import '../lib/core/memory/original_recall.dart';
import '../lib/core/memory/recall_provider.dart';
import '../lib/core/memory/turn_recall_trace.dart';
import '../lib/core/models/chat_message.dart';
import '../lib/features/system/memory_benchmark.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
}

class _MeteredCloud extends QwenRecallClient {
  _MeteredCloud(this.attempt) : super('invalid.example', 'offline-only');
  final int attempt;
  int documentBatches = 0;
  Float32List _vector() => Float32List(1024)..[0] = 1;

  @override
  Future<Float32List> embedQuery(String text, Duration budget) async {
    await recordUsage({'request_id':'query-$attempt', 'usage':{'total_tokens':3}});
    return _vector();
  }

  @override
  Future<List<Float32List>> embed(List<String> texts, Duration budget) async {
    documentBatches++;
    await recordUsage({'request_id':'sensitive-doc-id', 'usage':{'total_tokens':25}});
    return [for (final _ in texts) _vector()];
  }

  @override
  Future<List<double>> rank(String query, List<String> texts, Duration budget) async {
    if (attempt == 1) throw const RecallFailure('simulated interruption');
    await recordUsage({'request_id':'rank'});
    return List<double>.filled(texts.length, .95);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  late Directory root;
  late PathProviderPlatform saved;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('r12-exam-');
    saved = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(root.path);
  });
  tearDown(() async {
    PathProviderPlatform.instance = saved;
    await root.delete(recursive:true);
  });

  Future<Database> journal(File file) =>
      databaseFactoryFfi.openDatabase('${file.parent.path}/journal.sqlite');
  Future<Map> unpack(File file) async =>
      jsonDecode(utf8.decode(gzip.decode(await file.readAsBytes()))) as Map;

  test('R12 successful vectors survive interrupted rerank, cached resume and repeated receipts', () async {
    final exam = MemoryExam22('dev','NAT',(_) {},useQwen:true);
    final db = await AppDatabase.simulation(databaseFactoryFfi, LocalSemanticIndex(enabled:false));
    addTearDown(db.close);
    await db.insertMessage(ChatMessage(id:'p-4-u',role:'user',content:'船票 G501',
        createdAt:DateTime(2025,12,23)));
    final file = await exam.export();
    Future<String> run(_MeteredCloud api) async {
      final log = await journal(file);
      try {
        final request = OriginalRequest.exam(qwen:true,check:(){},show:(_) {},
            cachePath:'${root.path}/vectors.db',
            onUsage:(id,tokens)=>exam.recordRecallUsage(log,id,tokens));
        return await OriginalRecall(db,request,TurnRecallTrace(),connect:() async=>api)
            .search(query:'船票编号是什么？',now:DateTime(2026,1,1,18),recent:[],
                excluded:{},factSources:{},alreadyQuoted:{});
      } finally {
        await log.close();
      }
    }
    final first = _MeteredCloud(1);
    await expectLater(run(first),throwsA(isA<RecallFailure>()));
    expect(first.documentBatches,1);
    expect((await exam.status())['recall_tokens'],28);
    final resumed = _MeteredCloud(2);
    expect(await run(resumed),contains('G501'));
    expect(resumed.documentBatches,0);
    expect(exam.liveRecallTokens,31);
    expect(exam.liveRecallUnknown,1);
    final log = await journal(file);
    try {
      await exam.recordRecallUsage(log,'sensitive-doc-id',25);
      await exam.recordRecallUsage(log,'rank',null);
      expect(exam.liveRecallTokens,31);
      expect(exam.liveRecallUnknown,1);
      await exam.recordRecallUsage(log,'rank',7);
      await exam.recordRecallUsage(log,'rank',7);
      expect(exam.liveRecallTokens,38);
      expect(exam.liveRecallUnknown,0);
      await exam.recordRecallUsage(log,null,2);
      await exam.recordRecallUsage(log,null,2);
      expect((await log.query('records',columns:['key'])).toString(),
          isNot(contains('sensitive-doc-id')));
    } finally {
      await log.close();
    }
    final exported = await unpack(await exam.export());
    expect(exported['status']['recall_tokens'],42);
    expect(exported['status']['recall_unknown'],0);
    expect(exported['usage'],isEmpty);
    expect(await MemoryExam22('dev','NAT',(_) {},useQwen:false).status(),isEmpty);
    expect(await MemoryExam22('sealed','NAT',(_) {},useQwen:true).status(),isEmpty);
  });

  test('R12 missing or malformed Qwen usage differs from a real zero', () async {
    final api = QwenRecallClient('invalid.example','offline-only');
    final observed = <int?>[];
    api.onUsage = (_,tokens) async {observed.add(tokens);};
    for (final usage in [null,'missing',{'total_tokens':-1},{'total_tokens':0}]) {
      await api.recordUsage({'usage':usage});
    }
    expect(observed,[null,null,null,0]);
    expect(api.missing,3);
    expect(api.tokens,0);
  });

  test('R12 legacy judge configuration is retained but not claimed as the actual model', () async {
    final one = OfficialMemoryExam('demo',(_) {});
    final two = MemoryExam22('dev','NAT',(_) {});
    const legacy = {'model':'configured-only','stamp':'old'};
    const current = {'model':'official-returned','provider':'deepseek','fallback':true};
    final old = await journal(await one.export());
    try {
      await one.put(old,'judge:q1',legacy);
      await one.put(old,'summary',{'scored':1});
      await one.put(old,'pending:q2',current);
    } finally {
      await old.close();
    }
    final modern = await journal(await two.export());
    try {
      await two.put(modern,'review:q1:0',{'id':'q1','k':0,'calls':[legacy,current]});
    } finally {
      await modern.close();
    }
    final exported1 = await unpack(await one.export());
    final exported2 = await unpack(await two.export());
    final calls = exported2['review'].single['calls'];
    for (final oldReview in [exported1['reviews'].single,calls.first]) {
      expect(oldReview['model'],'unknown');
      expect(oldReview['configured_model'],'configured-only');
      expect(oldReview['provider'],'unknown');
      expect(oldReview['fallback'],isNull);
    }
    expect(calls.last,current);
    expect(exported1['pending_reviews'].single,current);
  });
}
