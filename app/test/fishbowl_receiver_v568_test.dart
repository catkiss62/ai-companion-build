// The old tests drove a second Dart implementation of GET /turns, startup,
// delivery queues and retries. These belong to the official JS runner now.
// Exercise only the app's lease, mode and online evidence against real SQLite.
import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/fishbowl/dsh/transport.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'support/dsh_process.dart';

// Match PrivateNodeService.connect: one process at a time, persistent
// state/sha256(key) directories, fresh process after every close.
class _RotatingNode implements DshTransport {
  _RotatingNode(this.root);
  final Directory root;
  OfflineNode? node;
  String? current;
  @override
  Future<Object?> request(
    String key,
    String method,
    Map<String, dynamic> data, {
    required DshCallback callback,
    Future<bool> Function()? cancelled,
    Duration? timeout,
  }) async {
    if (key != current) {
      expect(method, 'start');
      await node?.dispose();
      final label = sha256.convert(utf8.encode(key));
      node = OfflineNode();
      await node!.open(workspace: Directory('${root.path}/state/$label'));
      current = key;
    }
    return node!.request(key, method, data, callback: callback);
  }

  @override
  Future<void> close(String key) async {
    if (current != key) return;
    await node!.close(key);
    current = null;
    node = null;
  }
}

class _Transport implements DshTransport {
  final requests = <String>[];
  final closes = <String>[];
  final started = <String>[];
  final ruleSources = <Object?>[];
  bool failStart = false;
  late DshCallback current;
  @override
  Future<Object?> request(
    String key,
    String method,
    Map<String, dynamic> data, {
    required DshCallback callback,
    Future<bool> Function()? cancelled,
    Duration? timeout,
  }) async {
    if (method == 'start') {
      started.add(key);
      ruleSources.add(data['ruleSource']);
      if (failStart) throw StateError('offline startup failure');
    }
    if (method == 'setMode') current = callback;
    requests.add(method == 'setMode' ? "mode:${data['mode']}" : method);
    return null;
  }

  @override
  Future<void> close(String key) async => closes.add(key);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late Database db;
  late IslandStore store;
  late DateTime now;
  late IslandService service;
  late _Transport host;
  late int epoch;
  late String nonce;

  IslandService engine([DshTransport? transport]) => IslandService(
    client: IslandClient(open: () => throw StateError('unexpected HTTP')),
    clock: () => now,
    store: store,
    dshTransport: transport ?? host,
    readCredential: () async =>
        jsonEncode({'nonce': nonce, 'id': 'fish', 'token': 'fbo_testfixture'}),
    writeCredential: (_) async {},
    eraseCredential: () async {},
  );

  setUp(() async {
    now = DateTime.utc(2026, 12, 14);
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 9,
        onCreate: (d, _) => IslandStore.create(d),
      ),
    );
    store = IslandStore(open: () async => db);
    await store.save('fish', {'id': 'fish', 'state': 'ready'}, now);
    await store.setEnabled('fish', true);
    await store.autonomy('fish', true);
    host = _Transport();
    nonce = 'A';
    service = engine();
    await service.synchronizeLineage('first');
    epoch = (await service.dshProfile())!['epoch'] as int;
  });

  tearDown(() async => db.close());

  test(
    'off, paused, sync, rest and explicit window select the official mode',
    () {
      const profile = {'enabled': true, 'autonomous': true};
      String? mode(Map? p, {bool rest = false, bool window = false}) =>
          IslandReceiver.selectMode(p, resting: rest, timed: window);
      expect(mode(null), isNull);
      expect(mode({'enabled': false}), isNull);
      expect(mode({'enabled': true}, window: true), 'sync');
      expect(mode(profile), 'active');
      expect(mode(profile, rest: true), 'sync');
      expect(mode(profile, rest: true, window: true), 'active');
      expect(mode({...profile, 'state': 'paused'}, window: true), 'passive');
      expect(mode({...profile, 'websitePaused': true}), 'passive');
    },
  );

  test(
    'one owner, continuous heartbeats and no revival after expiry',
    () async {
      final other = engine();
      final old = (await service.acquireDshLease(nonce, epoch, 'active'))!;
      expect(await old(), isFalse);
      expect(await other.acquireDshLease(nonce, epoch, 'active'), isNull);
      await service.recordDshPoll('fish', epoch, status: 200);
      expect(service.dshOnline, isTrue);
      now = now.add(const Duration(seconds: 10));
      await service.acquireDshLease(nonce, epoch, 'active');
      expect(await old(), isFalse);
      expect(service.dshOnline, isTrue);
      now = now.add(const Duration(minutes: 1));
      expect(service.dshOnline, isFalse);
      final next = (await other.acquireDshLease(nonce, epoch, 'active'))!;
      expect(await old(), isTrue);
      await service.releaseDshLease();
      expect(await next(), isFalse);
      expect(host.closes, isEmpty);
      await other.releaseDshLease();
      await service.acquireDshLease(nonce, epoch, 'active');
      expect(await old(), isTrue);
      expect(await next(), isTrue);
    },
  );

  test(
    'only an active GET response counts as online, no credentials in errors',
    () async {
      await service.acquireDshLease(nonce, epoch, 'sync');
      await service.recordDshPoll('fish', epoch, status: 200);
      expect(service.dshOnline, isFalse);
      await service.acquireDshLease(nonce, epoch, 'active');
      expect(service.dshOnline, isFalse);
      await service.recordDshPoll('fish', epoch + 1, status: 200);
      expect(service.dshOnline, isFalse);
      await service.recordDshPoll('fish', epoch, status: 200, turns: 3);
      expect(service.dshOnline, isTrue);
      await service.recordDshPoll(
        'fish',
        epoch,
        status: 429,
        error: StateError('fbo_testfixture'),
      );
      expect(service.dshOnline, isFalse);
      final stats = await service.receiverDiagnostics('fish');
      expect(stats['problem'], 'limit');
      expect(stats['received'], 3);
      expect(jsonEncode(stats), isNot(contains('fbo_testfixture')));
      await service.recordDshPoll('fish', epoch, status: 200);
      expect(service.dshOnline, isTrue);
      expect((await service.receiverDiagnostics('fish'))['reconnects'], 1);
    },
  );

  test(
    'only start and setMode cross the bridge, a mode switch revokes prior work',
    () async {
      final guard = (await service.acquireDshLease(nonce, epoch, 'active'))!;
      await service.dshBackground(nonce, 'active', cancelled: guard);
      final sync = (await service.acquireDshLease(nonce, epoch, 'sync'))!;
      await service.dshBackground(nonce, 'sync', cancelled: sync);
      expect(await guard(), isTrue);
      expect(await sync(), isFalse);
      expect(host.requests, ['start', 'mode:active', 'start', 'mode:sync']);
      await service.releaseDshLease();
      expect(await sync(), isTrue);
      expect(host.closes, hasLength(1));
    },
  );

  test(
    'restore, rebinding and disabling invalidate older generations',
    () async {
      final old = (await service.acquireDshLease(nonce, epoch, 'active'))!;
      await service.dshBackground(nonce, 'active', cancelled: old);
      await service.synchronizeLineage('restored');
      expect(await old(), isTrue);
      expect(host.closes, hasLength(1));
      epoch = (await service.dshProfile())!['epoch'] as int;
      final restored = (await service.acquireDshLease(nonce, epoch, 'active'))!;
      nonce = 'B';
      expect(await service.acquireDshLease('A', epoch, 'active'), isNull);
      final fresh = (await service.acquireDshLease(nonce, epoch, 'active'))!;
      expect(await restored(), isTrue);
      expect(await fresh(), isFalse);
      await store.setEnabled('fish', false);
      expect(await fresh(), isTrue);
    },
  );

  test(
    'the UI closes the exact background generation without starting one',
    () async {
      final ui = engine();
      final guard = (await service.acquireDshLease(nonce, epoch, 'active'))!;
      await service.dshBackground(nonce, 'active', cancelled: guard);
      final oldKey = host.started.single;
      await ui.dshStop(currentBinding: true);
      expect(host.closes, [oldKey]);
      expect(host.started, hasLength(1));
      await ui.synchronizeLineage('restored');
      expect(await guard(), isTrue);
      epoch = (await service.dshProfile())!['epoch'];
      final next = (await service.acquireDshLease(nonce, epoch, 'active'))!;
      await service.dshBackground(nonce, 'active', cancelled: next);
      expect(host.started.last, isNot(oldKey));
      await ui.setAutonomous(nonce, false);
      expect(host.closes.last, host.started.last);
      expect(await next(), isTrue);
      expect((await service.dshProfile())!['enabled'], isTrue);
      final activeKey = host.started.last;
      await service.dshBackground(nonce, 'sync', cancelled: () async => false);
      final syncKey = host.started.last;
      expect(syncKey, isNot(activeKey));
      await ui.enable(nonce, false);
      expect(host.closes.last, syncKey);
      await ui.enable(nonce, true);
      await engine().dshBackground(nonce, 'sync', cancelled: () async => false);
      expect(host.started.last, isNot(syncKey));
      expect(host.started.last, isNot(activeKey));
    },
  );

  test('same-key restart cannot reactivate an old callback', () async {
    Future<bool> alive() async => false;
    await service.dshBackground(nonce, 'active', cancelled: alive);
    final callback = host.current;
    await service.dshStop();
    await service.dshBackground(nonce, 'active', cancelled: alive);
    expect(host.started.first, host.started.last);
    await expectLater(
      callback('fetch', {
        '__key': host.started.first,
        'url': 'https://api.fishbowltown.com/town/api/outside/turns',
        'credential': true,
        'method': 'GET',
      }, alive),
      throwsA(
        isA<IslandError>().having((e) => e.message, 'message', contains('失效')),
      ),
    );
  });

  test(
    'generation survives reopen and budget edits, disabling rotates it',
    () async {
      await db.execute('DROP TABLE island_dsh_generation');
      await IslandStore.prepareDsh(db);
      Future<String> start() async {
        await engine().dshBackground(
          nonce,
          'active',
          cancelled: () async => false,
        );
        return host.started.last;
      }

      final initial = await start();
      await service.configure(nonce, 201, islandQuotas);
      await IslandStore.prepareDsh(db);
      expect(await start(), initial);
      await service.setAutonomous(nonce, false);
      expect(host.closes.last, initial);
      await store.autonomy('fish', true);
      final fresh = await start();
      expect(fresh, isNot(initial));
      await IslandStore.prepareDsh(db);
      expect(await start(), fresh);
    },
  );

  test(
    'rules transfer once across consecutive switches, never after a restore or rebind',
    () async {
      Future<void> start() =>
          engine().dshBackground(nonce, 'sync', cancelled: () async => false);
      String label(String key) => sha256.convert(utf8.encode(key)).toString();
      await start();
      final initial = host.started.last;
      expect(host.ruleSources.last, isNull);
      await service.setAutonomous(nonce, false);
      await service.enable(nonce, false);
      await service.enable(nonce, true);
      await IslandStore.prepareDsh(db);
      host.failStart = true;
      await expectLater(start(), throwsStateError);
      expect(host.ruleSources.last, label(initial));
      host.failStart = false;
      await start();
      final after = host.started.last;
      expect(after, isNot(initial));
      expect(host.ruleSources.last, label(initial));
      await start();
      expect(host.ruleSources.last, isNull);
      await service.enable(nonce, false);
      await service.enable(nonce, true);
      await start();
      expect(host.ruleSources.last, label(after));
      await service.enable(nonce, false);
      await service.enable(nonce, true);
      await service.synchronizeLineage('restored');
      await start();
      expect(host.ruleSources.last, isNull);
      await service.enable(nonce, false);
      nonce = 'B';
      await store.save('fish', {'id': 'fish'}, now, resetSwitch: true);
      await service.enable(nonce, true);
      await start();
      expect(host.ruleSources.last, isNull);
    },
  );

  test(
    'official journal survives switch rotations, clear, and process restart but not restore',
    () async {
      final root = await Directory.systemTemp.createTemp('town-control-');
      final node = _RotatingNode(root);
      addTearDown(() async {
        await node.node?.dispose();
        await root.delete(recursive: true);
      });
      final ui = engine(node);
      Future<bool> live() async => false;
      var seq = 0;
      Future<void> write(Map<String, dynamic> args) async {
        final result = await ui.dshInvoke(
          nonce,
          'fishbowl_town_rules',
          args,
          messageId: 'test-${++seq}',
          effectId: 'rules-$seq',
          cancelled: live,
        );
        expect(result['journalSaved'], true);
      }

      const both = (text: '常去环岛', spend: true, promise: true);
      await write({
        'text': both.text,
        'hold': ['spend', 'promise'],
      });
      final key = node.current;
      await ui.setAutonomous(nonce, false);
      expect(await ui.islandRules(nonce, cancelled: live), both);
      expect(node.current, isNot(key));
      await store.autonomy('fish', true);
      await ui.setAutonomous(nonce, false);
      await ui.enable(nonce, false);
      await ui.enable(nonce, true);
      expect(await ui.islandRules(nonce, cancelled: live), both);
      await write({
        'clear': true,
        'hold': ['promise'],
      });
      await ui.dshStop(currentBinding: true);
      await ui.enable(nonce, false);
      await ui.enable(nonce, true);
      expect(await ui.islandRules(nonce, cancelled: live), (
        text: '',
        spend: false,
        promise: true,
      ));
      await ui.synchronizeLineage('different-save');
      expect(await ui.islandRules(nonce, cancelled: live), (
        text: '',
        spend: false,
        promise: false,
      ));
    },
    skip: !OfflineNode.available(),
  );

  test(
    'poll metrics preserve private bookmarks but diagnostics never expose them',
    () async {
      final bookmark = {
        'epoch': epoch,
        'pages': {'novel1': 12},
      };
      await db.insert('island_receiver_state', {
        'fish': 'fish',
        'stats': jsonEncode({'reading': bookmark}),
      });
      await service.acquireDshLease(nonce, epoch, 'active');
      await service.recordDshPoll('fish', epoch, status: 200);
      final raw = jsonDecode(
        (await db.query('island_receiver_state')).single['stats'] as String,
      );
      expect(raw['reading'], bookmark);
      expect(
        await service.receiverDiagnostics('fish'),
        isNot(contains('reading')),
      );
    },
  );
}
