import 'core/diagnostics/daily_spend.dart';
import 'core/valley/valley_decision.dart';
import 'core/ai/deepseek_balance.dart';
import 'core/creative/creative_worker.dart';
import 'core/desire/daily_wake_store.dart';
import 'core/fishbowl/island_background.dart';
import 'core/diagnostics/unhandled_error_recorder.dart';
import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'core/ai/deepseek_client.dart';
import 'core/ai/durable_generation_recovery.dart';
import 'core/ai/durable_generation_runner.dart';
import 'core/ai/memory_extractor.dart';
import 'core/database/app_database.dart';
import 'core/mcp/cedar_game_arrangements.dart';
import 'core/phone/calendar_reminder_store.dart';
import 'core/desire/desire_engine.dart';
import 'core/desire/proactive_engine.dart';
import 'core/diagnostics/model_usage_telemetry.dart';
import 'core/diagnostics/runtime_error_category.dart';
import 'core/maintenance/recovery_orchestrator.dart';
import 'core/platform/android_bridge.dart';
import 'core/platform/background_chat_command_server.dart';
import 'core/storage/secure_config.dart';
import 'core/storage/portable_companion_storage.dart';
import 'core/sync/snapshot_restore_coordinator.dart';

const _startupChannel = MethodChannel('ai_companion/background_commands');

// The native watchdog must acknowledge the protected section BEFORE this
// engine can take the media lease. Progress never enables chat commands.
Future<bool> _startupStage(String phase) async {
  if (!Platform.isAndroid) return true;
  return await _startupChannel.invokeMethod<bool>(
    'backgroundStartupStage', phase,
  ) == true;
}

@pragma('vm:entry-point')
Future<void> companionBackgroundMain() async {
  WidgetsFlutterBinding.ensureInitialized();
  DailySpend.install(AppDatabase.instance);
  UnhandledErrorRecorder(runtime: 'background').install();
  final db = AppDatabase.instance;
  if (!await _startupStage('waiting_media')) return;
  try {
    await SnapshotRestoreCoordinator(db, PortableCompanionStorage()).ensureRecovered(
      onMediaAcquired: () {
        _startupStage('recovering').ignore();
      },
      retryLimit: const Duration(seconds: 90),
    );
  } catch (_) {
    // Recovery has unwound and released its leases. Native retries are safe.
    await _startupStage('recovery_failed');
    rethrow;
  }
  if (!await _startupStage('services')) return;
  await CedarGameArrangementStore(db).migrateLegacy();
  DeepSeekBalance.installDailySampling(db);
  unawaited(ValleyDecision.register(db));
  if (Platform.isAndroid) {
    try { await CalendarReminderStore(db).sync(); } catch (_) {}
  }
  final desire = DesireEngine(db);
  // A transfer freeze must interrupt background provider waits immediately.
  // Otherwise a stalled Cedar or recovery request can keep the orchestrator
  // lease for minutes while backup/restore waits only 90 seconds.
  final client = DeepSeekClient(
    abortWhen: () async => !await db.brainWorkAllowed(),
    onUsage: (event) => ModelUsageTelemetry.record(db, event),
  );
  final proactive = ProactiveEngine(
    db: db,
    desireEngine: desire,
    ai: client,
    android: AndroidBridge.instance,
  );
  final memoryExtractor = MemoryExtractor(
    db: db,
    client: client,
    desireEngine: desire,
  );
  final generationRunner = DurableGenerationRunner(
    db: db,
    client: client,
    secureConfig: SecureConfig.instance,
  );
  final generationRecovery = DurableGenerationRecovery(
    db: db,
    runner: generationRunner,
  );
  final orchestrator = RecoveryOrchestrator(
    db: db,
    generationRecovery: generationRecovery,
    memoryExtractor: memoryExtractor,
    proactive: proactive,
  );
  CreativeWorker.startPolling(db, triggerSource: 'background_poll');
  unawaited(IslandBackground.run(db));
  final wakeGate = _WakeGate();
  final chatCommands = BackgroundChatCommandServer(
    db: db,
    onWake: wakeGate.request,
  );
  chatCommands.start();

  // Give plugins/channels only a brief settling window. Durable recovery should
  // not sit idle for the old unconditional 20-second startup delay.
  await Future<void>.delayed(const Duration(seconds: 2));

  var wakeReason = 'background_engine_start';
  while (true) {
    var interval = const Duration(minutes: 10);
    try {
      if (await db.brainWorkAllowed()) {
        await DailyWakeStore.read(await db.database, DateTime.now());
      }
      final result = await orchestrator.runOnce(wakeReason: wakeReason);
      interval = result.nextDelay;
      await _clearBackgroundErrorSafely(db);
    } catch (error) {
      await _recordBackgroundErrorSafely(db, error);
      interval = const Duration(minutes: 10);
    }
    wakeReason = await wakeGate.wait(interval) ?? 'scheduled';
  }
}

Future<void> _clearBackgroundErrorSafely(AppDatabase db) async {
  try {
    if (!await db.brainWorkAllowed()) return;
    await db.setSettingsAtomically({
      'last_background_error': '',
      'last_background_error_category': 'none',
    });
  } catch (_) {}
}

Future<void> _recordBackgroundErrorSafely(AppDatabase db, Object error) async {
  try {
    if (!await db.brainWorkAllowed()) return;
    final previous =
        int.tryParse(await db.getSetting('background_error_count') ?? '') ?? 0;
    final raw = error.toString();
    await db.setSettingsAtomically({
      'background_error_count': (previous + 1).toString(),
      'last_background_error': raw.length <= 320 ? raw : raw.substring(0, 320),
      'last_background_error_category': classifyRuntimeError(error),
      'last_background_error_at': DateTime.now().millisecondsSinceEpoch.toString(),
    });
  } catch (_) {}
}

class _WakeGate {
  Completer<String?>? _waiter;
  bool _pending = false;
  String _pendingReason = 'native_wake';

  void request(String reason) {
    final normalized = reason.trim().isEmpty ? 'native_wake' : reason.trim();
    final waiter = _waiter;
    if (waiter != null && !waiter.isCompleted) {
      waiter.complete(normalized);
      return;
    }
    _pending = true;
    _pendingReason = normalized;
  }

  Future<String?> wait(Duration timeout) async {
    if (_pending) {
      _pending = false;
      return _pendingReason;
    }
    final completer = Completer<String?>();
    _waiter = completer;
    try {
      return await completer.future.timeout(timeout, onTimeout: () => null);
    } finally {
      if (identical(_waiter, completer)) _waiter = null;
    }
  }
}
