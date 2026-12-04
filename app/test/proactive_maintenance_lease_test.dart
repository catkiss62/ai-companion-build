import 'dart:async';
import 'dart:io';

import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/desire/desire_engine.dart';
import 'package:ai_companion_localfirst/core/desire/proactive_engine.dart';
import 'package:ai_companion_localfirst/core/platform/android_bridge.dart';
import 'package:ai_companion_localfirst/core/relationship/relationship_assimilator.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _PausedAssimilation extends Fake implements RelationshipAssimilator {
  final entered = Completer<void>();
  final result = Completer<int>();

  @override
  Future<int> assimilatePending({int limit = 12}) {
    entered.complete();
    return result.future;
  }
}

class _MaintenanceEngine extends ProactiveEngine {
  _MaintenanceEngine(AppDatabase db, this.assimilation)
    : super(
        db: db,
        desireEngine: DesireEngine(db),
        ai: DeepSeekClient(),
        android: AndroidBridge.instance,
      );

  final _PausedAssimilation assimilation;

  @override
  RelationshipAssimilator get relationshipAssimilator => assimilation;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late AppDatabase otherDb;
  late _MaintenanceEngine engine;
  late _MaintenanceEngine otherEngine;

  setUp(() async {
    // App and background engines in one Android process share this identity.
    const bridge = MethodChannel('ai_companion/system');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      bridge,
      (call) async =>
          call.method == 'runtimeProcessEpoch' ? 'lease-test-process' : null,
    );
    addTearDown(() => messenger.setMockMethodCallHandler(bridge, null));
    final dir = await Directory.systemTemp.createTemp('maintenance-lease-');
    addTearDown(() => dir.delete(recursive: true));
    final path = '${dir.path}/companion.sqlite';
    db = await AppDatabase.createForTesting(databaseFactoryFfi, path: path);
    addTearDown(db.closeForTesting);
    otherDb = await AppDatabase.createForTesting(
      databaseFactoryFfi,
      path: path,
      reopenExisting: true,
    );
    addTearDown(otherDb.closeForTesting);
    await db.setSetting('cedar_toy_enabled', '0');
    engine = _MaintenanceEngine(db, _PausedAssimilation());
    otherEngine = _MaintenanceEngine(otherDb, _PausedAssimilation());
  });

  test(
    'local maintenance excludes other engines until asynchronous failure',
    () async {
      final failure = StateError('injected maintenance failure');
      final settled = expectLater(
        engine.maintainLocalStateOnly(),
        throwsA(same(failure)),
      );
      await engine.assimilation.entered.future;
      try {
        expect(await otherDb.tryAcquireProactiveLease(), isFalse);
        expect(await otherEngine.maintainLocalStateOnly(), isNull);
        expect(
          (await otherEngine.evaluate(forceForDebug: true)).writerBusy,
          isTrue,
        );
        expect(otherEngine.assimilation.entered.isCompleted, isFalse);
      } finally {
        engine.assimilation.result.completeError(failure);
        await settled;
      }
      expect(await otherDb.tryAcquireProactiveLease(), isTrue);
      await otherDb.releaseProactiveLease();
    },
  );

  test('normal skip for an active chat returns the writer lease', () async {
    expect(await otherDb.tryAcquireLocalLease('chat_turn_lease'), isTrue);
    expect(await engine.maintainLocalStateOnly(), isNull);
    expect(engine.assimilation.entered.isCompleted, isFalse);
    expect(await otherDb.tryAcquireProactiveLease(), isTrue);
    await otherDb.releaseProactiveLease();
    await otherDb.releaseLocalLease('chat_turn_lease');
  });
}
