import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../lib/core/database/app_database.dart';
import '../lib/core/memory/original_index_lease.dart';
import '../lib/core/memory/original_recall.dart';
import '../lib/core/memory/recall_provider.dart';
import '../lib/core/memory/turn_recall_trace.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  late Directory root;
  late AppDatabase db;

  File index(String character) =>
      File('${root.path}/ordinary-${List.filled(64, character).join()}.sqlite');

  Future<void> changeGeneration() async {
    final sql = await db.database;
    expect(await sql.rawUpdate(
      "UPDATE settings SET value = '51' WHERE key = 'state_generation'",
    ), 1);
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('r13-index-');
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
  });
  tearDown(() async {
    await db.closeForTesting();
    await root.delete(recursive: true);
  });

  test('R13 a live recall after restore retires only previous ordinary indexes', () async {
    FlutterSecureStorage.setMockInitialValues({});
    await const RecallSettings(enabled: true, cloud: false).save();
    final keep = [
      File('${root.path}/original-v1.sqlite'),
      File('${root.path}/ordinary-custom.sqlite'),
      File('${index("a").path}.copy'),
      File('${root.path}/ai_companion.db'),
    ];
    for (final file in keep) {
      await file.writeAsString('keep');
    }

    Future<File> search() async {
      final trace = TurnRecallTrace();
      await OriginalRecall(db, const OriginalRequest.live(), trace,
          cacheDirectory: () async => root).search(
        query: '之前的船票是哪个编号？', now: DateTime(2026, 1, 8),
        recent: [], excluded: {}, factSources: {}, alreadyQuoted: {},
      );
      expect(trace.originalStatus?['error'], isNull);
      return root.listSync().whereType<File>().singleWhere((file) =>
          file.path.endsWith('.sqlite') && !keep.any((k) => k.path == file.path));
    }

    final first = await search();
    expect((await search()).path, first.path);
    for (final suffix in ['-wal', '-shm', '-journal']) {
      await File('${first.path}$suffix').writeAsString('retired');
    }
    await changeGeneration();
    final current = await search();
    expect(current.path, isNot(first.path));
    expect(await current.exists(), isTrue);
    expect(root.listSync().where((e) => e.path.startsWith(first.path)), isEmpty);
    for (final file in keep) {
      expect(await file.readAsString(), 'keep');
    }
  });

  test('R13 a bounded sweep resumes without deleting unrelated files', () async {
    final current = await index('f').create();
    final fence = (await db.captureBrainWorkFence())!;
    final retired = [
      for (final key in ['a', 'b', 'c', 'd', 'e']) await index(key).create(),
    ];
    Future<void> sweep() async {
      final lease = (await OriginalIndexLease.acquire(db, fence, current.path))!;
      await lease.release();
    }
    await sweep();
    expect(retired.where((f) => f.existsSync()), hasLength(1));
    await sweep();
    expect(retired.where((f) => f.existsSync()), isEmpty);
    expect(await current.exists(), isTrue);
  });

  test('R13 a live second process protects the index until it exits', () async {
    final old = await index('a').create();
    final dir = await Directory('${old.path}.readers').create();
    final script = await File('${root.path}/reader.dart').writeAsString(r"""
import 'dart:io';
Future<void> main(List<String> args) async {
  final pin = File('${args.first}/$pid-12345678-1234-4234-9234-123456789abc');
  final owner = await pin.open(mode: FileMode.append);
  await owner.lock(FileLock.exclusive);
  stdout.writeln('ready');
  await stdin.first;
  await owner.close();
}
""");
    final child = await Process.start('dart', [script.path, dir.path]);
    addTearDown(() async {
      child.kill();
      await child.exitCode;
    });
    final ready = await child.stdout.transform(utf8.decoder)
        .transform(const LineSplitter()).first;
    expect(ready, 'ready');
    final current = await index('b').create();
    final fence = (await db.captureBrainWorkFence())!;
    Future<void> sweep() async {
      final lease = (await OriginalIndexLease.acquire(db, fence, current.path))!;
      await lease.release();
    }
    await sweep();
    expect(await old.exists(), isTrue);
    expect(dir.listSync(), hasLength(1));
    child.stdin.writeln('exit');
    await child.stdin.close();
    expect(await child.exitCode, 0);
    await sweep();
    expect(await old.exists(), isFalse);
    expect(await current.exists(), isTrue);
  }, skip: Platform.isWindows);

  test('R13 overlapping readers survive stale cleanup and late completion', () async {
    final first = await index('a').create();
    final old = (await db.captureBrainWorkFence())!;
    final a = (await OriginalIndexLease.acquire(db, old, first.path))!;
    final b = (await OriginalIndexLease.acquire(db, old, first.path))!;
    await a.release(discard: true);
    expect(await first.exists(), isTrue);

    await changeGeneration();
    final current = await index('b').create();
    final fence = (await db.captureBrainWorkFence())!;
    Future<void> sweep() async {
      final next = (await OriginalIndexLease.acquire(db, fence, current.path))!;
      await next.release();
    }
    await sweep();
    expect(await first.exists(), isTrue);
    expect(await OriginalIndexLease.acquire(db, old, first.path), isNull);
    await b.release();
    expect(await current.exists(), isTrue);
    await sweep();
    expect(await first.exists(), isFalse);
    expect(await current.exists(), isTrue);
  });
}
