import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ai_companion_localfirst/features/video/shared_video_task.dart';
import 'package:ai_companion_localfirst/features/video/video_reader.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final host =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Map<String, dynamic> saved;
  late List<String> calls;
  late Completer<String> begin;
  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    calls = [];
    begin = Completer<String>();
    saved = {
      'id': 'a',
      'at': 123,
      'phase': 'paused',
      'bv': 'test',
      'title': '标题',
      'number': 2,
      'cid': 42,
      'part': '第二集',
      'seconds': 120,
      'link': 'test?p=2',
      'note': '看结尾',
      'mobile': false,
      'uniform': false,
      'checkpoint': {
        'duration': 120000,
        'segments': ['首段已分析'],
      },
    };
    host.setMockMethodCallHandler(WifiVideoClient.channel, (
      MethodCall c,
    ) async {
      calls.add(c.method);
      switch (c.method) {
        case 'loadJob':
          return jsonEncode(saved);
        case 'saveJob':
          saved = jsonDecode(c.arguments['value']);
          return null;
        case 'begin':
          return begin.future;
        case 'network':
          return false;
        default:
          return null;
      }
    });
  });
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    host.setMockMethodCallHandler(WifiVideoClient.channel, null);
  });
  test(
    'manual pause survives process recovery and a network permission change',
    () async {
      final task = SharedVideoTask();
      await task.initialize();
      expect(task.part!.cid, 42);
      await task.setMobile(true);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(calls, isNot(contains('begin')));
      expect(saved['phase'], 'paused');
      expect(saved['mobile'], isTrue);
      expect(saved['checkpoint']['segments'], ['首段已分析']);
      final work = task.resume();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(calls, contains('begin'));
      await task.cancel();
      begin.complete('superseded-session');
      await work;
      expect(saved['phase'], 'canceled');
      expect(calls, containsAllInOrder(['saveJob', 'clearJob', 'end']));
      expect(task.showCard, isFalse);
      expect(task.result, isNull);
    },
  );
  test(
    'a running job waits for permitted network after restart and can be canceled',
    () async {
      saved['phase'] = 'running';
      final task = SharedVideoTask();
      await task.initialize();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(task.phase, 'waiting');
      expect(calls, contains('network'));
      expect(calls, isNot(contains('begin')));
      await task.cancel();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(saved['phase'], 'canceled');
      expect(calls.last, 'clearJob');
    },
  );
}
