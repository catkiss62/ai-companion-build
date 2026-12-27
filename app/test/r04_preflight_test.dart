import 'dart:convert';

import 'package:ai_companion_localfirst/core/diagnostics/preflight_diagnostics.dart';
import 'package:ai_companion_localfirst/features/system/real_device_checkpoint_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('single-device checkpoint keeps actual synthesis and playback probes',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(500, 2800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(body: RealDeviceCheckpointPage()),
    ));
    for (final action in const [
      '运行快速自检', '运行深度自检', '运行合成诊断',
      '播放测试语音', '读取当前感知', '打开系统状态', '打开自检与诊断报告',
    ]) {
      expect(find.text(action), findsOneWidget);
    }
    for (final obsolete in const ['平板', '顶号', 'Nearby', 'JNI/MNN', '打开设备接管']) {
      expect(find.textContaining(obsolete), findsNothing);
    }
    expect(tester.takeException(), isNull);
  });

  const sentinel = '虚构的灰鲸七点半开花';
  final sample = PreflightSnapshot(
    createdAt: DateTime.utc(2026, 12, 21),
    deep: false,
    checks: const [PreflightCheck(id: 'transfer_lock', title: '锁', level: 'warn', summary: sentinel)],
    report: {
      'privacy': {'messageBodiesIncluded': false},
      'native': {'app': {'versionName': '0.42.369', 'versionCode': 613}, 'error': sentinel},
      'database': {
        'activeBrain': true, 'transferLock': false,
        'pendingOutbound': {'snapshotFp': sentinel},
        'restoreHealth': PreflightDiagnosticsService.restoreHealth('unknown',
            jsonEncode({'committed': true, 'calendarMirrorReplaced': false, 'detail': sentinel})),
      },
      'jevShortUsage': [{'context': sentinel}],
      'unexpectedFutureField': sentinel,
      'backupRestoreAttempts': [
        {'stage': 'writers', 'status': 'failed', 'path': sentinel, 'totalMs': 60},
      ],
    },
  );
  Map payload(String text) => jsonDecode(text.split('\n\n').last) as Map;

  test('full report warns about dialogue and retains the authorized trace', () {
    final text = PreflightDiagnosticsService.formatExport(sample, technical: false);
    expect(text.split('\n').first, contains('可能包含聊天原话'));
    expect(text, contains('v0.42.369+613'));
    final report = payload(text);
    expect(report['privacy']['messageBodiesIncluded'], isTrue);
    expect(report['privacy']['jevDecisionContextIncluded'], isTrue);
    expect(report['jevShortUsage'][0]['context'], sentinel);
  });

  test('technical summary uses a closed schema and cannot alter the full report', () {
    final text = PreflightDiagnosticsService.formatExport(sample, technical: true);
    expect(text, isNot(contains(sentinel)));
    final report = payload(text);
    expect(report['privacy']['messageBodiesIncluded'], isFalse);
    expect(report['privacy']['jevDecisionContextIncluded'], isFalse);
    expect(report.containsKey('jevShortUsage'), isFalse);
    expect(report['checks']['warnings'], 1);
    expect(report['database']['pendingOutbound'], isTrue);
    expect(report['database']['restoreHealth'], {
      'calendarMirrorReplaced': false, 'committed': true, 'outboundStage': 'unknown',
    });
    expect(report['backupRestoreAttempts'][0]['totalMs'], 60);
    expect(sample.report, contains('jevShortUsage'));
    expect(PreflightDiagnosticsService.restoreHealth(sentinel, '{'), isEmpty);
  });
}
