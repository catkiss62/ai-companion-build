import '../database/app_database.dart';
import '../diagnostics/proactive_policy_telemetry.dart';
import '../platform/android_bridge.dart';
import 'perception_interpreter.dart';
import 'recent_activity_signals.dart';

class CurrentDeviceContextCapture {
  const CurrentDeviceContextCapture({
    required this.at,
    required this.deviceState,
    required this.usage,
    required this.recentSignals,
    required this.deviceStateEvents,
    required this.interpretation,
  });

  final DateTime at;
  final DevicePerceptionState deviceState;
  final List<UsageEventInfo> usage;
  final List<Map<String, Object?>> recentSignals;
  final List<Map<String, Object?>> deviceStateEvents;
  final PerceptionInterpretation interpretation;
}

/// Refreshes only the model-facing, expiring view of the device's current
/// context. It never changes Desire, Thought, Presence Momentum or proactive
/// frequency, so it is safe to run immediately before every model prompt.
///
/// Raw package names and notification/Accessibility text remain temporary
/// local inputs. Only the interpreter's coarse human-level observations are
/// synchronized into Awareness.
class CurrentDeviceContextRefresher {
  CurrentDeviceContextRefresher({
    required this.db,
    required this.android,
    this.interpreter = const PerceptionInterpreter(),
  });

  final AppDatabase db;
  final AndroidBridge android;
  final PerceptionInterpreter interpreter;

  Future<CurrentDeviceContextCapture?> refresh({
    required String reason,
    DateTime? now,
  }) async {
    if (!await db.brainWorkAllowed()) return null;
    final session = await db.currentPerceptionSession();
    if (session == null) return null;

    try {
      final deviceState = await android.getPerceptionState();
      var usage =
          deviceState.usageAccess || deviceState.accessibilityConnected
              ? await android.getRecentUsage(minutes: 90)
              : const <UsageEventInfo>[];
      // Android stamps the live foreground result during the call. A cutoff
      // taken before dispatch would reject that sample as a future event.
      var instant = now ?? DateTime.now();
      final recentSignals = await recentActivitySignals(db, instant);
      final deviceStateEvents = await db.recentDeviceStateEvents();
      var interpretation = interpreter.interpret(
        usage: usage,
        recentSignals: recentSignals,
        deviceStateEvents: deviceStateEvents,
        deviceState: deviceState,
        now: instant,
      );
      final proactivePrompt = reason == 'prompt_proactive';
      var currentAppRetryUsed = false;
      if (proactivePrompt &&
          interpretation.currentAppLabel?.trim().isNotEmpty != true) {
        if (!deviceState.screenInteractive || deviceState.deviceLocked) {
          await db.recordProactivePolicyEvent(
            ProactivePolicyEvent(
              lane: 'current_app',
              sourceType: 'none',
              intentKind: 'none',
              outcome: 'retry_skipped_device_state',
              reasonTag: deviceState.deviceLocked
                  ? 'device_locked'
                  : 'screen_off',
              createdAt: instant,
            ),
          );
        } else if (deviceState.usageAccess ||
            deviceState.accessibilityConnected) {
          currentAppRetryUsed = true;
          final retried = await android.resolveCurrentAppWithRetries();
          if (retried != null) {
            instant = now ?? DateTime.now();
            usage = <UsageEventInfo>[...usage, retried];
            interpretation = interpreter.interpret(
              usage: usage,
              recentSignals: recentSignals,
              deviceStateEvents: deviceStateEvents,
              deviceState: deviceState,
              now: instant,
            );
          }
          final source = interpretation.currentAppSource ?? 'none';
          await db.recordProactivePolicyEvent(
            ProactivePolicyEvent(
              lane: 'current_app',
              sourceType: ProactivePolicyTelemetry.appSourceType(source),
              intentKind: 'none',
              outcome:
                  interpretation.currentAppLabel?.trim().isNotEmpty == true
                      ? 'resolved_after_retry'
                      : 'unresolved_after_retry',
              reasonTag: 'initial_miss',
              createdAt: instant,
            ),
          );
        } else {
          await db.recordProactivePolicyEvent(
            ProactivePolicyEvent(
              lane: 'current_app',
              sourceType: 'none',
              intentKind: 'none',
              outcome: 'unresolved_no_capability',
              reasonTag: 'initial_miss',
              createdAt: instant,
            ),
          );
        }
      } else if (proactivePrompt) {
        await db.recordProactivePolicyEvent(
          ProactivePolicyEvent(
            lane: 'current_app',
            sourceType: ProactivePolicyTelemetry.appSourceType(
              interpretation.currentAppSource ?? 'none',
            ),
            intentKind: 'none',
            outcome: 'resolved_first_try',
            reasonTag: 'prompt_proactive',
            createdAt: instant,
          ),
        );
      }

      // A transfer can begin while the Android snapshot is being interpreted.
      // Do not let the old device persist even short-lived Awareness after it
      // has lost Active Brain ownership.
      if (!await db.brainWorkAllowed() ||
          await db.currentPerceptionSession() != session) return null;
      await db.syncAwarenessObservations(
        perceptionSession: session,
        drafts: interpretation.observations,
        managedKeys: interpretation.managedKeys,
        now: instant,
      );
      if (!await db.brainWorkAllowed()) return null;

      final previousCount = int.tryParse(
            await db.getSetting('current_context_refresh_count') ?? '',
          ) ??
          0;
      await db.setSetting(
        'current_context_last_refresh_at',
        instant.millisecondsSinceEpoch.toString(),
      );
      await db.setSetting(
        'current_context_last_refresh_reason',
        _compact(reason, 80),
      );
      await db.setSetting(
        'current_context_refresh_count',
        '${previousCount + 1}',
      );
      await db.setSetting(
        'current_context_screen_interactive',
        deviceState.screenInteractive ? '1' : '0',
      );
      await db.setSetting(
        'current_context_device_locked',
        deviceState.deviceLocked ? '1' : '0',
      );
      await db.setSetting(
        'current_context_busy_score',
        interpretation.busyScore.toStringAsFixed(3),
      );
      await db.setSetting(
        'current_context_current_activity',
        interpretation.currentActivityKey ?? '',
      );
      await db.setSetting(
        'current_context_current_app_resolved',
        interpretation.currentAppLabel?.trim().isNotEmpty == true ? '1' : '0',
      );
      await db.setSetting(
        'current_context_current_app_source',
        interpretation.currentAppSource ?? 'none',
      );
      await db.setSetting(
        'current_context_dominant_activity',
        interpretation.dominantActivityKey ?? '',
      );
      await db.setSetting(
        'current_context_observation_count',
        '${interpretation.observations.length}',
      );
      await db.setSetting(
        'current_context_current_app_retry_used',
        currentAppRetryUsed ? '1' : '0',
      );
      await db.setSetting('current_context_last_error', '');

      // Tool reads use the capture directly, bypassing the Awareness query.
      if (await db.currentPerceptionSession() != session) return null;
      return CurrentDeviceContextCapture(
        at: instant,
        deviceState: deviceState,
        usage: usage,
        recentSignals: recentSignals,
        deviceStateEvents: deviceStateEvents,
        interpretation: interpretation,
      );
    } catch (error) {
      if (await db.brainWorkAllowed()) {
        await db.setSetting(
          'current_context_last_error',
          'refresh_failed:${error.runtimeType}',
        );
      }
      rethrow;
    }
  }

  String _compact(String value, int max) {
    final normalized = value.trim().isEmpty ? 'unspecified' : value.trim();
    return normalized.length <= max ? normalized : normalized.substring(0, max);
  }
}
