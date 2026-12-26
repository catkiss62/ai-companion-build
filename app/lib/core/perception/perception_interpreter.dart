import 'dart:math';
import 'notification_activity.dart';

import '../models/awareness_observation.dart';
import '../platform/android_bridge.dart';

class PerceptionInterpretation {
  const PerceptionInterpretation({
    required this.observations,
    required this.managedKeys,
    required this.busyScore,
    required this.notificationCount,
    required this.accessibilityEventCount,
    this.currentActivityKey,
    this.currentActivityLabel,
    this.currentAppLabel,
    this.currentAppSource,
    this.dominantActivityKey,
    this.dominantActivityLabel,
    this.dominantActivityMinutes = 0,
    this.appSwitchesLast30Minutes = 0,
  });

  final List<AwarenessObservationDraft> observations;
  final Set<String> managedKeys;
  final double busyScore;
  final int notificationCount;
  final int accessibilityEventCount;
  final String? currentActivityKey;
  final String? currentActivityLabel;
  final String? currentAppLabel;
  final String? currentAppSource;
  final String? dominantActivityKey;
  final String? dominantActivityLabel;
  final int dominantActivityMinutes;
  final int appSwitchesLast30Minutes;
}

/// Pure local interpretation. No model/API call is used here.
///
/// Package names and external text are allowed as temporary inputs for local
/// classification, but observation summaries never contain those raw values.
class PerceptionInterpreter {
  const PerceptionInterpreter();

  static const Set<String> usageManagedKeys = {
    'current_app',
    'current_activity',
    'recent_activity',
    'app_switching',
    'availability',
  };

  static const Set<String> deviceManagedKeys = {
    'screen_state',
  };

  static const Set<String> notificationManagedKeys = {
    'notification_pressure',
  };

  PerceptionInterpretation interpret({
    required List<UsageEventInfo> usage,
    required List<Map<String, Object?>> recentSignals,
    required List<Map<String, Object?>> deviceStateEvents,
    required DevicePerceptionState deviceState,
    required DateTime now,
  }) {
    final screenSession = _screenSessionWindow(
      deviceStateEvents: deviceStateEvents,
      screenInteractive: deviceState.screenInteractive,
      now: now,
    );
    final sessionUsage = usage
        .where((event) => !event.timestamp.isBefore(screenSession.start))
        .where((event) => !event.timestamp.isAfter(screenSession.end))
        .toList(growable: false);
    final facts = _summarizeUsage(sessionUsage, screenSession.end);
    final signalFacts = _summarizeSignals(recentSignals, now);
    final observations = <AwarenessObservationDraft>[];
    final managed = <String>{...deviceManagedKeys};

    final hasAppContext =
        deviceState.usageAccess || deviceState.accessibilityConnected;
    if (hasAppContext) {
      managed.addAll(usageManagedKeys);
      _addUsageObservations(
        observations,
        facts,
        now,
        screenInteractive: deviceState.screenInteractive,
      );
    }
    if (deviceState.notificationListenerConnected) {
      managed.addAll(notificationManagedKeys);
      _addNotificationObservation(observations, signalFacts, now);
    }
    _addScreenObservation(
      observations,
      deviceState: deviceState,
      deviceStateEvents: deviceStateEvents,
      now: now,
    );

    final busyScore = _busyScore(
      usage: facts,
      signals: signalFacts,
      deviceState: deviceState,
      now: now,
    );
    if (hasAppContext && deviceState.screenInteractive && busyScore >= 0.56) {
      observations.add(
        AwarenessObservationDraft(
          kind: 'availability',
          summary: busyScore >= 0.74
              ? '近期手机活动较多；联系时可以轻一些，具体在做什么仍不确定。'
              : '近期有一些手机活动；不能据此判断用户正忙。',
          confidence: (0.58 + (busyScore - 0.56) * 0.9).clamp(0.58, 0.86).toDouble(),
          windowStart: now.subtract(const Duration(minutes: 15)),
          windowEnd: now,
          expiresAt: now.add(const Duration(minutes: 12)),
          dedupeKey: 'availability',
          sourceFingerprint: 'busy:${(busyScore * 10).round()}',
          metadata: {'busy_score': busyScore},
        ),
      );
    }

    return PerceptionInterpretation(
      observations: observations,
      managedKeys: managed,
      busyScore: busyScore,
      notificationCount: signalFacts.notificationCount,
      accessibilityEventCount: signalFacts.accessibilityEventCount,
      currentActivityKey:
          deviceState.screenInteractive ? facts.currentCategory : null,
      currentActivityLabel: !deviceState.screenInteractive ||
              facts.currentCategory == null
          ? null
          : _activityLabel(facts.currentCategory!),
      currentAppLabel:
          deviceState.screenInteractive ? facts.currentAppLabel : null,
      currentAppSource:
          deviceState.screenInteractive ? facts.currentSource : null,
      dominantActivityKey: facts.dominantCategory,
      dominantActivityLabel: facts.dominantCategory == null
          ? null
          : _activityLabel(facts.dominantCategory!),
      dominantActivityMinutes: facts.dominantMinutes,
      appSwitchesLast30Minutes: facts.switchesLast30Minutes,
    );
  }

  void _addUsageObservations(
    List<AwarenessObservationDraft> out,
    _UsageFacts facts,
    DateTime now, {
    required bool screenInteractive,
  }) {
    final currentApp = facts.currentAppLabel?.trim();
    if (screenInteractive && currentApp != null && currentApp.isNotEmpty) {
      out.add(
        AwarenessObservationDraft(
          kind: 'current_app',
          summary: '当前打开的是 $currentApp。',
          confidence: 0.90,
          windowStart:
              facts.currentStartedAt ?? now.subtract(const Duration(minutes: 2)),
          windowEnd: now,
          expiresAt: now.add(const Duration(minutes: 5)),
          dedupeKey: 'current_app',
          sourceFingerprint: 'current_app:${_stableLabelKey(currentApp)}',
          metadata: {
            'source': facts.currentSource ?? 'android_usage_label',
          },
        ),
      );
    }

    final current = facts.currentCategory;
    if (screenInteractive && current != null && current != 'unknown') {
      out.add(
        AwarenessObservationDraft(
          kind: 'current_activity',
          summary: '现在大概在${_activityPhrase(current)}。',
          confidence: 0.74,
          windowStart: facts.currentStartedAt ?? now.subtract(const Duration(minutes: 4)),
          windowEnd: now,
          expiresAt: now.add(const Duration(minutes: 12)),
          dedupeKey: 'current_activity',
          sourceFingerprint: 'current:$current',
          metadata: {'activity': current},
        ),
      );
    }

    final dominant = facts.dominantCategory;
    if (dominant != null && facts.dominantMinutes >= 20 && facts.dominantShare >= 0.42) {
      final confidence = (0.56 + facts.dominantShare * 0.35 + min(45, facts.dominantMinutes) / 500)
          .clamp(0.60, 0.90)
          .toDouble();
      final phrase = dominant == 'unknown'
          ? '持续使用手机'
          : '主要在${_activityPhrase(dominant)}';
      out.add(
        AwarenessObservationDraft(
          kind: 'recent_activity',
          summary: screenInteractive
              ? '本次亮屏期间$phrase。'
              : '这次熄屏之前的一段时间$phrase；之后的熄屏不能算作继续使用。',
          confidence: screenInteractive ? confidence : min(confidence, 0.58),
          windowStart: now.subtract(const Duration(minutes: 90)),
          windowEnd: now,
          expiresAt: now.add(
            screenInteractive
                ? const Duration(minutes: 75)
                : const Duration(minutes: 20),
          ),
          dedupeKey: 'recent_activity',
          sourceFingerprint:
              'recent:$dominant:${_bucket(facts.dominantMinutes, 10)}:${_bucket((facts.dominantShare * 100).round(), 10)}',
          metadata: {
            'activity': dominant,
            'minutes': facts.dominantMinutes,
            'share': facts.dominantShare,
            'screen_session': screenInteractive ? 'current' : 'before_off',
          },
        ),
      );
    }

    if (screenInteractive && facts.switchesLast30Minutes >= 9) {
      final confidence = (0.58 + (facts.switchesLast30Minutes - 9) * 0.025)
          .clamp(0.58, 0.82)
          .toDouble();
      out.add(
        AwarenessObservationDraft(
          kind: 'app_switching',
          summary: '最近30分钟有多次应用切换；这只能说明手机活动，不能确定在工作、休息或是否忙碌。',
          confidence: confidence,
          windowStart: now.subtract(const Duration(minutes: 30)),
          windowEnd: now,
          expiresAt: now.add(const Duration(minutes: 25)),
          dedupeKey: 'app_switching',
          sourceFingerprint: 'switches:${_bucket(facts.switchesLast30Minutes, 3)}',
          metadata: {'switches_30m': facts.switchesLast30Minutes},
        ),
      );
    }
  }

  void _addNotificationObservation(
    List<AwarenessObservationDraft> out,
    _SignalFacts signals,
    DateTime now,
  ) {
    if (signals.recentMessages < 5) return;
    final confidence = (0.54 + min(12, signals.notificationCount) * 0.02)
        .clamp(0.56, 0.78)
        .toDouble();
    out.add(
      AwarenessObservationDraft(
        kind: 'notification_pressure',
        summary: '最近5分钟观察到${signals.recentMessages}次新的聊天通知内容；只说明消息到达，不代表你正在回复或忙碌。',
        confidence: confidence,
        windowStart: now.subtract(const Duration(minutes: 5)),
        windowEnd: now,
        expiresAt: now.add(const Duration(minutes: 3)),
        dedupeKey: 'notification_pressure',
        sourceFingerprint: 'notifications:${_bucket(signals.notificationCount, 3)}',
        metadata: {'count_30m': signals.notificationCount, 'new_content_5m': signals.recentMessages, 'count_kind': 'communication_content'},
      ),
    );
  }

  void _addScreenObservation(
    List<AwarenessObservationDraft> out, {
    required DevicePerceptionState deviceState,
    required List<Map<String, Object?>> deviceStateEvents,
    required DateTime now,
  }) {
    if (deviceState.screenInteractive) {
      return;
    }
    DateTime? lastOff;
    for (final row in deviceStateEvents) {
      if ((row['event_type'] as String? ?? '') != 'screen_off') continue;
      final millis = (row['occurred_at'] as num?)?.toInt();
      if (millis == null) continue;
      final value = DateTime.fromMillisecondsSinceEpoch(millis);
      if (lastOff == null || value.isAfter(lastOff)) lastOff = value;
    }
    final offFor = lastOff == null ? null : now.difference(lastOff);
    final minutes = offFor?.inMinutes;
    final summary = minutes != null && minutes >= 15
        ? '屏幕已经熄灭一段时间，可能在休息或暂时离开手机。'
        : '屏幕现在是熄灭的，可能暂时没有在看手机。';
    out.add(
      AwarenessObservationDraft(
        kind: 'screen_state',
        summary: summary,
        confidence: lastOff == null ? 0.72 : 0.91,
        windowStart: lastOff ?? now,
        windowEnd: now,
        expiresAt: now.add(const Duration(minutes: 10)),
        dedupeKey: 'screen_state',
        sourceFingerprint: minutes == null
            ? 'screen:off'
            : 'screen:off:${_bucket(minutes, 10)}',
        metadata: {
          if (minutes != null) 'off_minutes': minutes,
          'locked': deviceState.deviceLocked,
        },
      ),
    );
  }

  _ScreenSessionWindow _screenSessionWindow({
    required List<Map<String, Object?>> deviceStateEvents,
    required bool screenInteractive,
    required DateTime now,
  }) {
    DateTime? latestOn;
    DateTime? latestOff;
    for (final row in deviceStateEvents) {
      final type = row['event_type']?.toString() ?? '';
      final millis = (row['occurred_at'] as num?)?.toInt();
      if (millis == null || millis <= 0) continue;
      final at = DateTime.fromMillisecondsSinceEpoch(millis);
      if (type == 'screen_on' || type == 'user_present') {
        if (latestOn == null || at.isAfter(latestOn)) latestOn = at;
      } else if (type == 'screen_off') {
        if (latestOff == null || at.isAfter(latestOff)) latestOff = at;
      }
    }
    final end = screenInteractive &&
            (latestOff == null || latestOff.isBefore(now))
        ? now
        : latestOff ?? now;
    DateTime start;
    if (latestOn != null && !latestOn.isAfter(end)) {
      start = latestOn;
    } else {
      start = end.subtract(const Duration(minutes: 90));
    }
    if (latestOff != null && screenInteractive && latestOff.isAfter(start)) {
      // Missing screen_on/user_present events must not let UsageStats bridge a
      // known hard screen-off boundary.
      start = latestOff;
    }
    return _ScreenSessionWindow(start: start, end: end);
  }

  _UsageFacts _summarizeUsage(List<UsageEventInfo> events, DateTime now) {
    if (events.isEmpty) return const _UsageFacts();
    final sorted = [...events]..sort((a, b) => a.timestamp.compareTo(b.timestamp));
    final labelByPackage = <String, String>{};
    final elapsedByCategory = <String, int>{};
    String? currentPackage;
    String? currentCategory;
    String? currentAppLabel;
    String? currentSource;
    DateTime? currentStartedAt;
    String? lastForegroundPackage;
    var switchesLast30 = 0;
    final switchSince = now.subtract(const Duration(minutes: 30));

    // Keep sub-minute visits until all intervals in the category are summed.
    // A new foreground also ends the previous one if Android omitted its pause.
    void closeInterval(DateTime end) {
      final start = currentStartedAt;
      if (start == null || !end.isAfter(start)) return;
      final key = currentCategory ?? 'unknown';
      elapsedByCategory[key] = (elapsedByCategory[key] ?? 0) +
          end.difference(start).inMilliseconds;
    }

    for (final event in sorted) {
      final category = _resolvedCategory(event);
      final label = event.appLabel.trim();
      if (label.isNotEmpty) labelByPackage[event.packageName] = label;
      if (event.eventType == 'foreground') {
        if (currentPackage != event.packageName) {
          closeInterval(event.timestamp);
          currentStartedAt = event.timestamp;
          currentCategory = category;
        } else if (category != 'unknown') {
          // The live resolver appends a second foreground sample at read time.
          currentCategory = category;
        }
        currentPackage = event.packageName;
        currentAppLabel = labelByPackage[event.packageName];
        currentSource = event.contextSource;
        if (!event.timestamp.isBefore(switchSince) &&
            lastForegroundPackage != null &&
            lastForegroundPackage != event.packageName) {
          switchesLast30++;
        }
        lastForegroundPackage = event.packageName;
      } else if (event.eventType == 'background' &&
          currentPackage == event.packageName) {
        closeInterval(event.timestamp);
        currentPackage = null;
        currentCategory = null;
        currentAppLabel = null;
        currentSource = null;
        currentStartedAt = null;
      }
    }
    closeInterval(now);

    final entries = elapsedByCategory.entries
        .where((e) => e.value >= Duration.millisecondsPerMinute).toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    final total = elapsedByCategory.values.fold<int>(0, (sum, ms) => sum + ms);
    final dominant = entries.isEmpty ? null : entries.first;
    int minutes(int ms) => (ms ~/ Duration.millisecondsPerMinute).clamp(0, 90).toInt();
    return _UsageFacts(
      currentCategory: currentCategory,
      currentAppLabel: currentAppLabel,
      currentSource: currentSource,
      currentStartedAt: currentStartedAt,
      durationsByCategory: {for (final e in entries) e.key: minutes(e.value)},
      switchesLast30Minutes: switchesLast30,
      dominantCategory: dominant?.key,
      dominantMinutes: dominant == null ? 0 : minutes(dominant.value),
      dominantShare: dominant == null || total <= 0 ? 0 : dominant.value / total,
    );
  }

  _SignalFacts _summarizeSignals(List<Map<String, Object?>> rows, DateTime now) {
    final notifications = NotificationActivity.collect(rows, now);
    return _SignalFacts(
      notificationCount: notifications.count30m,
      recentMessages: notifications.recentCount(now),
      accessibilityEventCount: rows.where((r) => r['source'] == 'accessibility').length,
    );
  }

  double _busyScore({
    required _UsageFacts usage,
    required _SignalFacts signals,
    required DevicePerceptionState deviceState,
    required DateTime now,
  }) {
    if (!deviceState.screenInteractive) return 0.12;
    var score = 0.10;
    if (usage.currentCategory != null) score += 0.24;
    score += (usage.dominantMinutes / 90 * 0.30).clamp(0.0, 0.30);
    score += (usage.switchesLast30Minutes / 18 * 0.18).clamp(0.0, 0.18);
    score += (signals.recentMessages / 12 * 0.12).clamp(0.0, 0.12);
    score += (signals.accessibilityEventCount / 35 * 0.08).clamp(0.0, 0.08);
    if (deviceState.deviceLocked) score -= 0.08;
    final hour = now.hour;
    if (hour >= 0 && hour < 7) score -= 0.08;
    return score.clamp(0.0, 1.0).toDouble();
  }

  String _resolvedCategory(UsageEventInfo event) {
    final native = event.appCategory.trim().toLowerCase();
    if (native.isNotEmpty && native != 'unknown') return native;
    final p = event.packageName.toLowerCase();
    if (_containsAny(p, const ['youtube', 'bilibili', 'douyin', 'tiktok', 'netflix', 'video'])) {
      return 'video';
    }
    if (_containsAny(p, const ['spotify', 'music', 'podcast', 'audio'])) return 'audio';
    if (_containsAny(p, const ['chrome', 'browser', 'firefox', 'edge'])) return 'browser';
    if (_containsAny(p, const ['wechat', 'weixin', 'telegram', 'discord', 'whatsapp', 'instagram', 'twitter', 'facebook', 'reddit'])) {
      return 'social';
    }
    if (_containsAny(p, const ['maps', 'map', 'navigation'])) return 'maps';
    return 'unknown';
  }

  bool _containsAny(String value, List<String> fragments) =>
      fragments.any(value.contains);

  String _stableLabelKey(String value) {
    var hash = 0x811c9dc5;
    for (final code in value.codeUnits) {
      hash ^= code;
      hash = (hash * 0x01000193) & 0x7fffffff;
    }
    return hash.toRadixString(16);
  }

  String _activityPhrase(String category) => switch (category) {
        'game' => '玩游戏',
        'audio' => '听音乐或音频',
        'video' => '看视频',
        'image' => '看图片',
        'social' => '社交或聊天',
        'news' => '看资讯',
        'maps' => '使用地图或导航',
        'productivity' => '使用工作或学习类应用',
        'browser' => '浏览网页',
        _ => '使用手机',
      };

  String _activityLabel(String category) => switch (category) {
        'game' => '游戏',
        'audio' => '音频',
        'video' => '视频',
        'image' => '图片',
        'social' => '社交或聊天',
        'news' => '资讯',
        'maps' => '地图或导航',
        'productivity' => '工作或学习',
        'browser' => '网页浏览',
        _ => '手机使用',
      };

  int _bucket(int value, int size) => (value ~/ size) * size;
}

class _UsageFacts {
  const _UsageFacts({
    this.currentCategory,
    this.currentAppLabel,
    this.currentSource,
    this.currentStartedAt,
    this.durationsByCategory = const {},
    this.switchesLast30Minutes = 0,
    this.dominantCategory,
    this.dominantMinutes = 0,
    this.dominantShare = 0,
  });

  final String? currentCategory;
  final String? currentAppLabel;
  final String? currentSource;
  final DateTime? currentStartedAt;
  final Map<String, int> durationsByCategory;
  final int switchesLast30Minutes;
  final String? dominantCategory;
  final int dominantMinutes;
  final double dominantShare;
}

class _ScreenSessionWindow {
  const _ScreenSessionWindow({required this.start, required this.end});

  final DateTime start;
  final DateTime end;
}

class _SignalFacts {
  const _SignalFacts({
    this.notificationCount = 0,
    this.recentMessages = 0,
    this.accessibilityEventCount = 0,
  });

  final int notificationCount;
  final int recentMessages;
  final int accessibilityEventCount;
}
