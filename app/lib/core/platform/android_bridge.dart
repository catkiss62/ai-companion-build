import 'dart:convert';
import 'dart:async';

import 'package:flutter/services.dart';

class UsageEventInfo {
  const UsageEventInfo({
    required this.packageName,
    required this.timestamp,
    required this.eventType,
    this.appCategory = 'unknown',
    this.appLabel = '',
    this.contextSource = 'usage_events',
  });

  final String packageName;
  final DateTime timestamp;
  final String eventType;
  final String appCategory;
  final String appLabel;
  final String contextSource;

  factory UsageEventInfo.fromMap(Map<Object?, Object?> map) {
    return UsageEventInfo(
      packageName: map['packageName'] as String? ?? '',
      timestamp: DateTime.fromMillisecondsSinceEpoch(
        (map['timestamp'] as num?)?.toInt() ?? 0,
      ),
      eventType: map['eventType'] as String? ?? 'unknown',
      appCategory: map['appCategory'] as String? ?? 'unknown',
      appLabel: map['appLabel'] as String? ?? '',
      contextSource: map['contextSource'] as String? ?? 'usage_events',
    );
  }
}


class DevicePerceptionState {
  const DevicePerceptionState({
    required this.usageAccess,
    required this.screenInteractive,
    required this.deviceLocked,
    required this.notificationListenerConnected,
    required this.accessibilityConnected,
  });

  final bool usageAccess;
  final bool screenInteractive;
  final bool deviceLocked;
  final bool notificationListenerConnected;
  final bool accessibilityConnected;

  factory DevicePerceptionState.fromMap(Map<Object?, Object?> map) {
    bool b(String key) => map[key] == true;
    return DevicePerceptionState(
      usageAccess: b('usageAccess'),
      screenInteractive: b('screenInteractive'),
      deviceLocked: b('deviceLocked'),
      notificationListenerConnected: b('notificationListenerConnected'),
      accessibilityConnected: b('accessibilityConnected'),
    );
  }
}

class CapabilityStatus {
  const CapabilityStatus({
    required this.overlay,
    required this.usage,
    required this.accessibility,
    required this.notificationListener,
    required this.postNotifications,
    required this.overlayRunning,
    required this.overlayEntryMode,
    required this.overlayPetSize,
    this.overlayPetTouchSupported,
    required this.backgroundBrainReady,
    required this.overlayUserEnabled,
    required this.overlayVisible,
    required this.overlayChatExpanded,
    required this.overlayBubbleAttached,
    required this.overlayBubbleTouchable,
    required this.overlayPositionSafe,
    required this.overlayChatWindowAttached,
    required this.overlayLastTouchAt,
    required this.overlayLastTouchAction,
    required this.overlaySelfHealCount,
    required this.notificationListenerConnected,
    required this.accessibilityConnected,
    required this.accessibilityLastConnectedAt,
    required this.accessibilityLastDisconnectedAt,
    required this.accessibilityLastInterruptAt,
    required this.accessibilityLastReason,
    required this.accessibilityComponentMatch,
    required this.accessibilityEnabledEntryCount,
    required this.accessibilityPackageEntryCount,
    required this.accessibilityStatusProbeAt,
    required this.accessibilityServiceGeneration,
    required this.accessibilityConnectCount,
    required this.accessibilityDisconnectCount,
    required this.accessibilityInterruptCount,
    required this.accessibilityDestroyCount,
    required this.accessibilityEventCount,
    required this.accessibilityAllowedEventCount,
    required this.accessibilityLastEventAt,
    required this.accessibilityLastEventType,
    required this.accessibilityLastEventPackageHash,
    required this.accessibilityLastWindowEventAt,
    required this.accessibilityLastRootAt,
    required this.processStartedAt,
    required this.appVisible,
    required this.screenInteractive,
    required this.deviceLocked,
    required this.lastServiceStart,
    required this.lastServiceStop,
    required this.lastServiceReason,
  });

  final bool overlay;
  final bool usage;
  final bool accessibility;
  final bool notificationListener;
  final bool postNotifications;
  final bool overlayRunning;
  final String overlayEntryMode;
  final String overlayPetSize;
  final bool? overlayPetTouchSupported;
  final bool backgroundBrainReady;
  final bool overlayUserEnabled;
  final bool overlayVisible;
  final bool overlayChatExpanded;
  final bool overlayBubbleAttached;
  final bool overlayBubbleTouchable;
  final bool overlayPositionSafe;
  final bool overlayChatWindowAttached;
  final DateTime? overlayLastTouchAt;
  final String overlayLastTouchAction;
  final int overlaySelfHealCount;
  final bool notificationListenerConnected;
  final bool accessibilityConnected;
  final DateTime? accessibilityLastConnectedAt;
  final DateTime? accessibilityLastDisconnectedAt;
  final DateTime? accessibilityLastInterruptAt;
  final String accessibilityLastReason;
  final bool accessibilityComponentMatch;
  final int accessibilityEnabledEntryCount;
  final int accessibilityPackageEntryCount;
  final DateTime? accessibilityStatusProbeAt;
  final int accessibilityServiceGeneration;
  final int accessibilityConnectCount;
  final int accessibilityDisconnectCount;
  final int accessibilityInterruptCount;
  final int accessibilityDestroyCount;
  final int accessibilityEventCount;
  final int accessibilityAllowedEventCount;
  final DateTime? accessibilityLastEventAt;
  final String accessibilityLastEventType;
  final String accessibilityLastEventPackageHash;
  final DateTime? accessibilityLastWindowEventAt;
  final DateTime? accessibilityLastRootAt;
  final DateTime? processStartedAt;
  final bool appVisible;
  final bool screenInteractive;
  final bool deviceLocked;
  final DateTime? lastServiceStart;
  final DateTime? lastServiceStop;
  final String lastServiceReason;

  String get accessibilityHealthState {
    final now = DateTime.now();
    if (accessibilityStatusProbeAt != null &&
        now.difference(accessibilityStatusProbeAt!).abs() >
            const Duration(minutes: 2)) {
      return 'STALE_UI';
    }
    if (!accessibilityComponentMatch && accessibilityPackageEntryCount > 0) {
      return 'COMPONENT_MISMATCH';
    }
    if (!accessibility) return 'SYSTEM_DISABLED';
    if (!accessibilityConnected) {
      final connectedBeforeProcess = accessibilityLastConnectedAt != null &&
          processStartedAt != null &&
          accessibilityLastConnectedAt!.isBefore(processStartedAt!);
      final noDisconnectAfterConnect = accessibilityLastConnectedAt != null &&
          (accessibilityLastDisconnectedAt == null ||
              accessibilityLastDisconnectedAt!
                  .isBefore(accessibilityLastConnectedAt!));
      if (connectedBeforeProcess && noDisconnectAfterConnect) {
        return 'PROCESS_RESTARTED';
      }
      return 'ENABLED_NOT_CONNECTED';
    }
    if (accessibilityEventCount <= 0 || accessibilityLastEventAt == null) {
      return 'CONNECTED_NO_EVENTS';
    }
    if (screenInteractive &&
        !deviceLocked &&
        now.difference(accessibilityLastEventAt!) >
            const Duration(minutes: 45)) {
      return 'EVENT_STREAM_STALLED';
    }
    return 'CONNECTED_EVENTS_OK';
  }

  factory CapabilityStatus.fromMap(Map<Object?, Object?> map) {
    bool b(String key) => map[key] == true;
    DateTime? date(String key) {
      final value = (map[key] as num?)?.toInt() ?? 0;
      return value <= 0 ? null : DateTime.fromMillisecondsSinceEpoch(value);
    }
    return CapabilityStatus(
      overlay: b('overlay'),
      usage: b('usage'),
      accessibility: b('accessibility'),
      notificationListener: b('notificationListener'),
      postNotifications: b('postNotifications'),
      overlayRunning: b('overlayRunning'),
      overlayEntryMode: map['overlayEntryMode'] as String? ?? 'bubble',
      overlayPetSize: map['overlayPetSize'] as String? ?? 'medium',
      overlayPetTouchSupported: map['overlayPetTouchSupported'] as bool?,
      backgroundBrainReady: b('backgroundBrainReady'),
      overlayUserEnabled: b('overlayUserEnabled'),
      overlayVisible: b('overlayVisible'),
      overlayChatExpanded: b('overlayChatExpanded'),
      overlayBubbleAttached: b('overlayBubbleAttached'),
      overlayBubbleTouchable: b('overlayBubbleTouchable'),
      overlayPositionSafe: b('overlayPositionSafe'),
      overlayChatWindowAttached: b('overlayChatWindowAttached'),
      overlayLastTouchAt: date('overlayLastTouchAt'),
      overlayLastTouchAction: map['overlayLastTouchAction'] as String? ?? '',
      overlaySelfHealCount: (map['overlaySelfHealCount'] as num?)?.toInt() ?? 0,
      notificationListenerConnected: b('notificationListenerConnected'),
      accessibilityConnected: b('accessibilityConnected'),
      accessibilityLastConnectedAt: date('accessibilityLastConnectedAt'),
      accessibilityLastDisconnectedAt:
          date('accessibilityLastDisconnectedAt'),
      accessibilityLastInterruptAt: date('accessibilityLastInterruptAt'),
      accessibilityLastReason:
          map['accessibilityLastReason'] as String? ?? '',
      accessibilityComponentMatch: b('accessibilityComponentMatch'),
      accessibilityEnabledEntryCount:
          (map['accessibilityEnabledEntryCount'] as num?)?.toInt() ?? 0,
      accessibilityPackageEntryCount:
          (map['accessibilityPackageEntryCount'] as num?)?.toInt() ?? 0,
      accessibilityStatusProbeAt: date('accessibilityStatusProbeAt'),
      accessibilityServiceGeneration:
          (map['accessibilityServiceGeneration'] as num?)?.toInt() ?? 0,
      accessibilityConnectCount:
          (map['accessibilityConnectCount'] as num?)?.toInt() ?? 0,
      accessibilityDisconnectCount:
          (map['accessibilityDisconnectCount'] as num?)?.toInt() ?? 0,
      accessibilityInterruptCount:
          (map['accessibilityInterruptCount'] as num?)?.toInt() ?? 0,
      accessibilityDestroyCount:
          (map['accessibilityDestroyCount'] as num?)?.toInt() ?? 0,
      accessibilityEventCount:
          (map['accessibilityEventCount'] as num?)?.toInt() ?? 0,
      accessibilityAllowedEventCount:
          (map['accessibilityAllowedEventCount'] as num?)?.toInt() ?? 0,
      accessibilityLastEventAt: date('accessibilityLastEventAt'),
      accessibilityLastEventType:
          map['accessibilityLastEventType'] as String? ?? '',
      accessibilityLastEventPackageHash:
          map['accessibilityLastEventPackageHash'] as String? ?? '',
      accessibilityLastWindowEventAt:
          date('accessibilityLastWindowEventAt'),
      accessibilityLastRootAt: date('accessibilityLastRootAt'),
      processStartedAt: date('processStartedAt'),
      appVisible: b('appVisible'),
      screenInteractive: b('screenInteractive'),
      deviceLocked: b('deviceLocked'),
      lastServiceStart: date('lastServiceStart'),
      lastServiceStop: date('lastServiceStop'),
      lastServiceReason: map['lastServiceReason'] as String? ?? '',
    );
  }
}

class AndroidBridge {
  AndroidBridge._() {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'calendarReminderChanged') _calendarReminderChanges.add(null);
      if (call.method == 'backupRestoreCopying' && call.arguments is String) {
        _backupCopy.add(call.arguments as String);
      }
      if (call.method == 'chatAttentionChanged') _attentionChanges.add(null);
      if (call.method == 'notificationRepliesChanged') {
        _replyChanges.add(null);
      }
      if (call.method == 'openChatLaunch') {
        _openChatLaunchController.add(null);
      }
    });
  }
  static final AndroidBridge instance = AndroidBridge._();

  static const MethodChannel _channel = MethodChannel('ai_companion/system');
  // Neither headless engines nor older hosts necessarily expose this reading.
  static Future<int?> snapshotAvailableBytes() async {
    try {
      return await _channel.invokeMethod<int>('snapshotAvailableBytes');
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  final StreamController<void> _openChatLaunchController =
      StreamController<void>.broadcast();

  final _calendarReminderChanges = StreamController<void>.broadcast();
  Stream<void> get calendarReminderChanges => _calendarReminderChanges.stream;

  Stream<void> get openChatLaunches => _openChatLaunchController.stream;

  String get packageNameHint => 'com.aicompanion.localfirst';

  Future<CapabilityStatus> capabilityStatus() async {
    final raw = await _channel.invokeMapMethod<Object?, Object?>('capabilityStatus');
    return CapabilityStatus.fromMap(raw ?? const {});
  }

  Future<Map<String, Object?>> quickPreflightStatus() => _readPreflight(quick: true);

  // Only coalesce overlapping full checks. A later check must see a new
  // child-process exit even when the app itself has not restarted.
  Future<Map<String, Object?>>? _preflightInFlight;
  Future<Map<String, Object?>> preflightStatus() =>
      _preflightInFlight ??= _readPreflight(quick: false).whenComplete(() {
        _preflightInFlight = null;
      });

  Future<Map<String, Object?>> _readPreflight({required bool quick}) async {
    final raw = await _channel.invokeMapMethod<Object?, Object?>(
      'preflightStatus', quick ? const {'quick': true} : null,
    );
    return Map<String, Object?>.from(raw ?? const {});
  }

  Future<List<Map<String, Object?>>> runtimeDiagnostics({int limit = 120}) async {
    final raw = await _channel.invokeListMethod<Object?>('runtimeDiagnostics', {'limit': limit});
    if (raw == null) return const [];
    return raw
        .whereType<Map>()
        .map((e) => Map<String, Object?>.from(e))
        .toList();
  }

  Future<void> clearRuntimeDiagnostics() =>
      _channel.invokeMethod<void>('clearRuntimeDiagnostics');

  Future<bool> syncCalendarReminders(List<Map<String, Object?>> entries, {
    String revision = '',
  }) async =>
      await _channel.invokeMethod<bool>('syncCalendarReminders', {
        'entries': entries,
        'revision': revision,
      }) ?? false;

  Future<Map<String, Object?>?> calendarReminderState() async {
    try {
      final raw = await _channel.invokeMapMethod<String, Object?>('calendarReminderState');
      return raw;
    } on MissingPluginException { return null; }
  }
  Future<void> markCalendarReminderDelivery(String occurrence, String outcome, {String revision = ''}) =>
      _channel.invokeMethod<void>('markCalendarReminderDelivery', {'occurrence': occurrence, 'outcome': outcome, 'revision': revision});
  Future<void> confirmCalendarReminder(String occurrence) =>
      _channel.invokeMethod<void>('confirmCalendarReminder', {'occurrence': occurrence});
  Future<void> openCalendarReminderCard([String occurrence = '']) =>
      _channel.invokeMethod<void>('openCalendarReminderCard', {'occurrence': occurrence});
  Future<Map<String, Object?>> calendarReminderPresentationStatus() async =>
      await _channel.invokeMapMethod<String, Object?>('calendarReminderPresentationStatus') ?? const {};
  Future<void> openCalendarReminderPresentationSettings(String kind) =>
      _channel.invokeMethod<void>('openCalendarReminderPresentationSettings', {'kind': kind});

  Future<bool> canScheduleExactReminders() async =>
      await _channel.invokeMethod<bool>('canScheduleExactReminders') ?? false;

  Future<void> openExactReminderSettings() =>
      _channel.invokeMethod<void>('openExactReminderSettings');

  Future<void> openReminderSoundSettings() =>
      _channel.invokeMethod<void>('openReminderSoundSettings');

  Future<List<Map<String, Object?>>> pendingStoppedReminders() async {
    final raw = await _channel.invokeListMethod<Object?>('pendingStoppedReminders');
    return raw?.whereType<Map>().map((item) =>
        Map<String, Object?>.from(item)).toList() ?? const [];
  }

  Future<void> acknowledgeStoppedReminder(String occurrence) =>
      _channel.invokeMethod<void>('acknowledgeStoppedReminder', {
        'occurrence': occurrence,
      });

  Future<void> recordTtsClientFailure({
    required String phase,
    required String language,
    required String code,
  }) async {
    try {
      await _channel.invokeMethod<void>('recordTtsClientFailure', {
        'phase': phase,
        'language': language,
        'code': code,
      });
    } catch (_) {
      // Diagnostics are best-effort and must not replace the visible failure.
    }
  }

  Future<void> openOverlaySettings() =>
      _channel.invokeMethod<void>('openOverlaySettings');

  Future<void> openUsageSettings() =>
      _channel.invokeMethod<void>('openUsageSettings');

  Future<void> openAccessibilitySettings() =>
      _channel.invokeMethod<void>('openAccessibilitySettings');

  Future<void> openNotificationListenerSettings() =>
      _channel.invokeMethod<void>('openNotificationListenerSettings');

  Future<void> openCompanionNotificationSettings({
    String soundKey = 'chime',
  }) =>
      _channel.invokeMethod<void>(
        'openCompanionNotificationSettings',
        {'soundKey': soundKey},
      );

  Future<bool> requestNotificationPermission() async =>
      await _channel.invokeMethod<bool>('requestNotificationPermission') ?? false;

  Future<void> openDesktopPetPreview() =>
      _channel.invokeMethod<void>('openDesktopPetPreview');

  Future<bool> openExternalHttpsUrl(String value) async {
    final uri = Uri.tryParse(value.trim());
    if (uri == null || uri.scheme != 'https' || uri.host.isEmpty) return false;
    try {
      return await _channel.invokeMethod<bool>(
            'openExternalHttpsUrl',
            {'url': uri.toString()},
          ) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<bool> saveImageToGallery({
    required String sourcePath,
    required String suggestedName,
    required String mimeType,
    required Future<bool> Function() stillCurrent,
  }) async {
    Future<Map<Object?, Object?>?> save({required bool requestAccess}) =>
        _channel.invokeMapMethod<Object?, Object?>(
          'saveImageToGallery',
          <String, Object?>{
            'sourcePath': sourcePath,
            'suggestedName': suggestedName,
            'mimeType': mimeType,
            'requestAccess': requestAccess,
          },
        );
    try {
      var raw = await save(requestAccess: true);
      // Only Android 9 and earlier can pause to ask for write permission.
      // A grant isn't a receipt. Resume once, only for the original selection.
      if (raw?['galleryPermissionGranted'] == true) {
        if (!await stillCurrent()) return false;
        raw = await save(requestAccess: false);
      }
      return raw?['saved'] == true;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  final _replyChanges = StreamController<void>.broadcast();
  Stream<void> get notificationRepliesChanged => _replyChanges.stream;

  Future<List<Map>> pendingNotificationReplies() async {
    final rows = await _channel.invokeListMethod<Object?>('pendingNotificationReplies');
    return rows?.whereType<Map>().toList() ?? const [];
  }

  Future<bool> finishNotificationReply(String id, String scope, String status, {String? text}) async =>
      await _channel.invokeMethod<bool>('finishNotificationReply', {
        'replyId': id, 'replyScope': scope, 'status': status, if (text != null) 'text': text,
      }) ?? false;

  Future<bool> consumeOpenChatLaunch() async {
    try {
      return await _channel.invokeMethod<bool>('consumeOpenChatLaunch') ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<void> startOverlay() => _channel.invokeMethod<void>('startOverlay');

  Future<void> stopOverlay() => _channel.invokeMethod<void>('stopOverlay');

  Future<void> setOverlayEntryMode(String mode) =>
      _channel.invokeMethod<void>('setOverlayEntryMode', {'mode': mode});

  Future<void> setPetOverlaySize(String size) =>
      _channel.invokeMethod<void>('setPetOverlaySize', {'size': size});

  Future<void> setOverlayDialogueColor(String color) async {
    try {
      await _channel.invokeMethod<void>(
        'setOverlayDialogueColor',
        {'color': color},
      );
    } on PlatformException {
      // Overlay color sync is presentation-only and must not block chat.
    } on MissingPluginException {
      // Widget tests and non-Android targets have no native overlay channel.
    }
  }

  Future<void> suspendOverlayForStandby() =>
      _channel.invokeMethod<void>('suspendOverlayForStandby');

  Future<void> reconcileOverlayAfterTakeover() =>
      _channel.invokeMethod<void>('reconcileOverlayAfterTakeover');

  Future<bool> beginSystemPickerOverlayGuard({required String reason}) async {
    try {
      return await _channel.invokeMethod<bool>(
            'beginSystemPickerOverlayGuard',
            {'reason': reason},
          ) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<bool> endSystemPickerOverlayGuard({required String reason}) async {
    try {
      return await _channel.invokeMethod<bool>(
            'endSystemPickerOverlayGuard',
            {'reason': reason},
          ) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<bool> wakeBackgroundBrain({String reason = 'full_app_wake'}) async =>
      await _channel.invokeMethod<bool>(
        'wakeBackgroundBrain',
        {'reason': reason},
      ) ??
      false;

  Future<void> setOverlayUnread(int count) =>
      _channel.invokeMethod<void>('setOverlayUnread', {'count': count});

  final _attentionChanges = StreamController<void>.broadcast();
  Stream<void> get chatAttentionChanged => _attentionChanges.stream;

  Future<void> incrementMessageUnread(String messageId) =>
      _channel.invokeMethod<void>('incrementOverlayUnread', {'messageId': messageId});

  Future<void> acknowledgePresentedChat(List<String> ids, String? scope) =>
      _channel.invokeMethod<void>('acknowledgePresentedChat', {
        'messageIds': ids, 'replyScope': scope,
      });

  Future<void> incrementOverlayUnread() =>
      _channel.invokeMethod<void>('incrementOverlayUnread');

  Future<void> clearOverlayUnread() =>
      _channel.invokeMethod<void>('clearOverlayUnread');

  Future<void> acknowledgeCompanionNotifications({
    String reason = 'full_chat_visible',
  }) =>
      _channel.invokeMethod<void>(
        'acknowledgeCompanionNotifications',
        {'reason': reason},
      );

  Future<void> setPetConversationState({
    required bool generationActive,
    required String generationPhase,
    required String ttsPhase,
  }) =>
      _channel.invokeMethod<void>('setPetConversationState', {
        'generationActive': generationActive,
        'generationPhase': generationPhase,
        'ttsPhase': ttsPhase,
      });

  Future<void> postCompanionNotification({
    required String title,
    required String body,
    required String? replyScope,
    required String messageId,
    String intentKind = '',
    String deliveryStyle = 'normal',
    String soundKey = 'chime',
  }) {
    if (replyScope == null) return Future<void>.value();
    return _channel.invokeMethod<void>('postCompanionNotification', {
      'title': title,
      'body': body,
      'replyScope': replyScope,
      'messageId': messageId,
      'intentKind': intentKind,
      'deliveryStyle': deliveryStyle,
      'soundKey': soundKey,
    });
  }

  Future<Map<String, Object?>> testCompanionNotification({
    String soundKey = 'chime',
  }) async {
    final raw = await _channel.invokeMapMethod<Object?, Object?>(
      'testCompanionNotification',
      {'soundKey': soundKey},
    );
    return _stringKeyMap(raw);
  }

  Future<Map<String, Object?>> previewCompanionNotificationSound({
    String soundKey = 'chime',
  }) async {
    final raw = await _channel.invokeMapMethod<Object?, Object?>(
      'previewCompanionNotificationSound',
      {'soundKey': soundKey},
    );
    return _stringKeyMap(raw);
  }

  Future<Map<String, Object?>> scheduleDelayedProactiveTest({
    Duration delay = const Duration(minutes: 5),
    String soundKey = 'chime',
  }) async {
    final raw = await _channel.invokeMapMethod<Object?, Object?>(
      'scheduleDelayedProactiveTest',
      {
        'delayMs': delay.inMilliseconds,
        'soundKey': soundKey,
      },
    );
    return _stringKeyMap(raw);
  }

  Future<Map<String, Object?>> delayedProactiveTestStatus() async {
    final raw = await _channel.invokeMapMethod<Object?, Object?>(
      'delayedProactiveTestStatus',
    );
    return _stringKeyMap(raw);
  }

  Future<Map<String, Object?>> cancelDelayedProactiveTest({
    required int expectedDueAt,
    required String reason,
  }) async {
    final raw = await _channel.invokeMapMethod<Object?, Object?>(
      'cancelDelayedProactiveTest',
      {
        'expectedDueAt': expectedDueAt,
        'reason': reason,
      },
    );
    return _stringKeyMap(raw);
  }

  Map<String, Object?> _stringKeyMap(Map<Object?, Object?>? raw) => {
        for (final entry in (raw ?? const <Object?, Object?>{}).entries)
          if (entry.key != null) entry.key.toString(): entry.value,
      };

  Future<String> deviceLabel() async =>
      await _channel.invokeMethod<String>('deviceLabel') ?? 'Android device';

  Future<String> runtimeProcessEpoch() async =>
      await _channel.invokeMethod<String>('runtimeProcessEpoch') ?? '';

  /// Best effort. Only fixed categories and a duration reach the native store.
  Future<void> noteLeaseRecovery(String kind, int elapsedMs, String reason) async {
    try {
      await _channel.invokeMethod<void>('noteLeaseRecovery', {
        'kind': kind, 'elapsedMs': elapsedMs, 'reason': reason,
      });
    } catch (_) {
      // Diagnostics must never prevent recovery or release of a lease.
    }
  }

  Future<void> setImmersiveChatPageVisible(bool visible) async {
    try {
      await _channel.invokeMethod<void>(
        'setImmersiveChatPageVisible',
        <String, Object?>{'visible': visible},
      );
    } on PlatformException {
      // Non-Android/test surfaces have no process-shared runtime gate.
    } on MissingPluginException {}
  }

  Future<bool> isImmersiveChatPageVisible() async {
    try {
      return await _channel.invokeMethod<bool>('isImmersiveChatPageVisible') ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<DevicePerceptionState> getPerceptionState() async {
    final raw = await _channel.invokeMapMethod<Object?, Object?>('getPerceptionState');
    return DevicePerceptionState.fromMap(raw ?? const {});
  }

  Future<List<UsageEventInfo>> getRecentUsage({int minutes = 60}) async {
    final raw = await _channel.invokeListMethod<Object?>('getRecentUsage', {
      'minutes': minutes,
    });
    if (raw == null) return const [];
    return raw
        .whereType<Map>()
        .map((e) => UsageEventInfo.fromMap(Map<Object?, Object?>.from(e)))
        .where((e) => e.packageName.isNotEmpty)
        .toList();
  }

  Future<UsageEventInfo?> resolveCurrentAppWithRetries() async {
    final raw = await _channel.invokeMapMethod<Object?, Object?>(
      'resolveCurrentAppWithRetries',
    );
    if (raw == null) return null;
    final value = UsageEventInfo.fromMap(raw);
    return value.packageName.isEmpty ? null : value;
  }

  Future<bool> saveManualSnapshot({
    required String sourcePath,
    required String passphrase,
    required String suggestedName,
  }) async {
    final raw = await _channel.invokeMapMethod<Object?, Object?>('saveManualSnapshot', {
      'sourcePath': sourcePath,
      'passphrase': passphrase,
      'suggestedName': suggestedName,
    });
    return raw?['saved'] == true;
  }

  Future<String?> openManualSnapshot({required String passphrase}) async {
    final raw = await _channel.invokeMapMethod<Object?, Object?>('openManualSnapshot', {
      'passphrase': passphrase,
    });
    return raw?['filePath'] as String?;
  }

  Future<bool> saveCollectedStickerZip(String path,String name) async {
    final result = await _channel.invokeMapMethod<String,dynamic>('saveCollectedStickerZip',
      {'sourcePath':path,'suggestedName':name});
    return result?['verified'] == true;
  }

  Future<Map<String, Object?>?> savePlainBackup({
    required String sourcePath,
    required String suggestedName,
  }) async {
    final raw = await _channel.invokeMapMethod<Object?, Object?>(
      'savePlainBackup',
      {
        'sourcePath': sourcePath,
        'suggestedName': suggestedName,
      },
    );
    if (raw == null) return null;
    return raw.map((key, value) => MapEntry(key.toString(), value));
  }

  final _backupCopy = StreamController<String>.broadcast();
  Stream<String> get backupCopy => _backupCopy.stream;

  Future<void> backupRestoreStage(String attempt, String stage, {String? writer}) async {
    try {
      await _channel.invokeMethod<void>('backupRestoreStage', {
        'attempt': attempt, 'stage': stage, 'writer': writer,
      });
    } on PlatformException { /* Timing is best effort. */ }
      on MissingPluginException { /* No Android host. */ }
  }

  Future<List<dynamic>> backupRestoreRecent() async {
    try {
      final raw = await _channel.invokeMethod<String>('backupRestoreRecent');
      return jsonDecode(raw ?? '[]') as List<dynamic>;
    } catch (_) { return const []; }
  }

  Future<Map<String, Object?>?> openPlainBackup({String? traceId}) async {
    final raw = await _channel.invokeMapMethod<Object?, Object?>(
      'openPlainBackup', {'attempt': traceId},
    );
    if (raw == null) return null;
    return raw.map((key, value) => MapEntry(key.toString(), value));
  }

  Future<Map<String, Object?>?> saveMultipartBackup({
    required String sourcePath,
    required String suggestedStem,
  }) async {
    final raw = await _channel.invokeMapMethod<Object?, Object?>(
      'saveMultipartBackup',
      {
        'sourcePath': sourcePath,
        'suggestedStem': suggestedStem,
      },
    );
    if (raw == null) return null;
    return raw.map((key, value) => MapEntry(key.toString(), value));
  }

  Future<Map<String, Object?>?> openMultipartBackup({String? traceId}) async {
    final raw = await _channel.invokeMapMethod<Object?, Object?>(
      'openMultipartBackup', {'attempt': traceId},
    );
    if (raw == null) return null;
    return raw.map((key, value) => MapEntry(key.toString(), value));
  }

  Future<bool> saveDiagnosticReport({
    required String sourcePath,
    required String suggestedName,
  }) async =>
      await _channel.invokeMethod<bool>('saveDiagnosticReport', {
        'sourcePath': sourcePath,
        'suggestedName': suggestedName,
      }) ??
      false;

  Future<bool> savePromptPack({
    required String content,
    required String suggestedName,
  }) async =>
      await _channel.invokeMethod<bool>('savePromptPack', {
        'content': content,
        'suggestedName': suggestedName,
      }) ??
      false;

  Future<String?> openPromptPack() =>
      _channel.invokeMethod<String>('openPromptPack');

  Future<String?> openTtsRoberta() =>
      _channel.invokeMethod<String>('openTtsRoberta');
}
