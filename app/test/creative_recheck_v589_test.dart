import 'dart:convert';

import 'package:ai_companion_localfirst/core/creative/creative_contract.dart';
import 'package:ai_companion_localfirst/core/creative/creative_recheck.dart';
import 'package:ai_companion_localfirst/core/creative/creative_store.dart';
import 'package:ai_companion_localfirst/core/creative/creative_worker.dart';
import 'package:ai_companion_localfirst/core/creative/creative_workspace.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'creative_agent_test.dart' as fixture;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late CreativeStore store;
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <Map>[];
  Future<Map<String, Object?>> Function(Map)? override;

  late CreativeRecheck recovery;
  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    recovery = CreativeRecheck(db);
    await db.setSetting('creative_migration_v589_v1', 'done');
    store = CreativeStore(db);
    calls.clear();
    override = null;
    messenger.setMockMethodCallHandler(CreativeWorker.preview, (method) async {
      expect(method.method, 'preview');
      final args = method.arguments as Map;
      calls.add(args);
      return fixture.nativePreviewResult(args, {
        'checks': ['step:1'],
        'milestone_steps': 1,
        'milestone_clicks': 2,
        if ((args['restore_assertions'] as List).isNotEmpty) 'save_count': 1,
        if (override != null) ...await override!(args),
      });
    });
  });
  tearDown(() async {
    messenger.setMockMethodCallHandler(CreativeWorker.preview, null);
    await db.closeForTesting();
  });

  Future<String> seed(
    String id, {
    bool restore = false,
    bool marked = true,
    bool staleReceipt = false,
  }) async {
    final html = '<html><body><button id="btn">$id</button></body></html>';
    final hash = CreativeContract.hash(html);
    const target = {'selector': '#btn', 'text': 'on'};
    final request = 'req-$id';
    final work = <String, dynamic>{
      'id': id,
      'request_id': request,
      'idea_id': id,
      'motive': '试做',
      'origin': 'autonomous',
      'status': 'paused',
      'visibility': 'private',
      'draft': hash,
      'preempt': 'import',
      'versions': [],
      'updated': 1,
      'model_turns': 24,
      if (marked) 'recheck_v589': true,
    };
    if (marked) work['recheck_identity_v589'] = CreativeRecheck.identity(work);
    final agent = CreativeWorkspace.create(id, request, html: html)
      ..['plan'] = {'title': id, 'intro': '按钮', 'interaction': 'local', 'milestone': target}
      ..['history'] = [
        {
          'role': 'assistant',
          'tool_calls': [
            {
              'id': 'p1',
              'function': {
                'name': 'work_preview',
                'arguments': jsonEncode({
                  'checks': [
                    {...target, 'click': '#btn', 'repeat': 2, 'wait_ms': 500},
                  ],
                  if (restore)
                    'restore_assertions': [
                      {'selector': '#btn', 'property': 'text', 'state_path': 'label'},
                    ],
                }),
              },
            },
          ],
        },
        {
          'role': 'tool',
          'tool_call_id': staleReceipt ? 'old' : 'p1',
          'content': jsonEncode({'ok': false, 'hash': hash, 'source_hash': hash}),
        },
      ];
    await db.setSettingsAtomically({
      CreativeStore.key(id): jsonEncode(work),
      CreativeWorkspace.key(id): jsonEncode(agent),
      CreativeContract.sourcePrefix + hash: html,
    });
    return hash;
  }

  test('two local replays publish once, preserving the saved steps and no chat receipts', () async {
    final hashes = {'a': await seed('a'), 'b': await seed('b', restore: true)};
    await seed('other', marked: false);
    final untouched = await store.get('other');
    await recovery.resumeInterrupted();
    await recovery.resumeInterrupted();
    expect(calls, hasLength(2));
    expect(calls.map((a) => (a['restore_assertions'] as List).length), unorderedEquals([0, 1]));
    for (final call in calls) {
      final check = (call['checks'] as List).single as Map;
      expect(check['repeat'], '2');
      expect(check['wait_ms'], '500');
    }
    for (final entry in hashes.entries) {
      final work = await store.get(entry.key);
      expect(work['status'], 'ready');
      expect(work['current'], entry.value);
      expect(work['versions'], [entry.value]);
      expect(work['visibility'], 'shared');
      expect(work['shelved_at'], isA<int>());
      expect(work['shared_at'], isNull);
      expect(work['completion_message_id'], isNull);
      expect(work['model_turns'], 24);
      expect(work['recheck_v589'], isNull);
      expect(work['recheck_identity_v589'], isNull);
      final agent = CreativeContract.decode(await db.getSetting(CreativeWorkspace.key(entry.key)));
      expect(agent['verification']['ok'], isTrue);
      expect(agent['verification']['hash'], entry.value);
    }
    expect(await store.get('other'), untouched);
  });

  test('failed restore proof keeps draft, clears marker and lets the other work finish', () async {
    final hash = await seed('a', restore: true);
    await seed('b');
    override = (args) async => {'restore_verified': false};
    await recovery.resumeInterrupted();
    await recovery.resumeInterrupted();
    expect(calls, hasLength(2));
    final failed = await store.get('a');
    expect(failed['status'], 'paused');
    expect(failed['draft'], hash);
    expect(failed['errors'], isNotEmpty);
    expect(failed['recheck_v589'], isNull);
    expect((await store.get('b'))['status'], 'ready');
  });

  test('rejects unpaired receipts and changed source without invoking WebView', () async {
    await seed('a', staleReceipt: true);
    final hash = await seed('b');
    await db.setSetting(CreativeContract.sourcePrefix + hash, 'changed');
    await recovery.resumeInterrupted();
    expect(calls, isEmpty);
    for (final id in ['a', 'b']) {
      final work = await store.get(id);
      expect(work['status'], 'paused');
      expect(work['errors'], isNotEmpty);
      expect(work['recheck_v589'], isNull);
    }
  });

  test('busy worker and unavailable WebView defer until a later launch', () async {
    await seed('a');
    expect(await db.tryAcquireLocalLease(CreativeWorker.lease), isTrue);
    await recovery.resumeInterrupted();
    expect(calls, isEmpty);
    await db.releaseLocalLease(CreativeWorker.lease);
    override = (_) async => {
      'ok': false,
      'errors': ['独立预览不可用：设备未就绪'],
    };
    await recovery.resumeInterrupted();
    expect(calls, hasLength(1));
    expect((await store.get('a'))['recheck_v589'], isTrue);
    override = null;
    await recovery.resumeInterrupted();
    expect((await store.get('a'))['status'], 'ready');
  });

  test('stale migration identity or an incomplete native run cannot publish', () async {
    await seed('a');
    final edited = await store.get('a');
    edited['recheck_identity_v589'] = 'stale';
    await db.setSetting(CreativeStore.key('a'), jsonEncode(edited));
    await seed('b');
    override = (_) async => {'checks': []};
    await recovery.resumeInterrupted();
    await recovery.resumeInterrupted();
    expect(calls, hasLength(1));
    for (final id in ['a', 'b']) {
      final work = await store.get(id);
      expect(work['status'], 'paused');
      expect(work['errors'], isNotEmpty);
      expect(work['recheck_v589'], isNull);
    }
  });

  test('discard stale native proof after restore or a competing edit', () async {
    await seed('a');
    override = (_) async {
      await db.setSetting('runtime_state_epoch_v1', 'new');
      return {};
    };
    await recovery.resumeInterrupted();
    expect((await store.get('a'))['status'], 'paused');
    override = (_) async {
      final key = CreativeWorkspace.key('a');
      final agent = CreativeContract.decode(await db.getSetting(key));
      await db.setSetting(key, jsonEncode({...agent, 'edited': true}));
      return {};
    };
    await recovery.resumeInterrupted();
    expect((await store.get('a'))['status'], 'paused');
    expect(calls, hasLength(2));
  });

  test('a restored epoch can finish a pending replay after a settled foreground session', () async {
    await recovery.resumeInterrupted();
    await seed('a');
    await recovery.resumeInterrupted();
    expect(calls, isEmpty);
    await db.setSetting('runtime_state_epoch_v1', 'import_2');
    await recovery.resumeInterrupted();
    expect(calls, hasLength(1));
    expect((await store.get('a'))['visibility'],'shared');
  });

  test('interrupted cleanup keeps live drafts, forestalls transfer and settles once', () async {
    await seed('a', marked: false);
    const key = 'creative_migration_v589_v1';
    final w = await store.get('a');
    await db.setSetting(key,'cleanup');
    await db.setSetting('transfer_lock','1');
    await recovery.resumeInterrupted();
    expect(await db.getSetting(key),'cleanup');
    await db.setSetting('transfer_lock','0');
    await recovery.resumeInterrupted();
    expect(await db.getSetting(key),'done');
    expect(await store.get('a'),w);
    expect(calls,isEmpty);
  });

  test('pending collector cannot touch a replacement save', () async {
    final fence = (await db.captureBrainWorkFence())!;
    await db.setSetting('runtime_state_epoch_v1', 'restored');
    const source = 'new work between checkpoints';
    final key = '${CreativeContract.sourcePrefix}${CreativeContract.hash(source)}';
    await db.setSetting(key,source);
    await store.collectUnusedSources(workFence: fence);
    expect(await db.getSetting(key),source);
  });
}
