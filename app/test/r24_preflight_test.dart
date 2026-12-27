import 'dart:async';

import 'package:ai_companion_localfirst/core/platform/android_bridge.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('ai_companion/system');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final bridge = AndroidBridge.instance;
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('version probe skips exits and overlapping full probes share only the current read', () async {
    var quickReads = 0;
    var fullReads = 0;
    final release = Completer<void>();
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'preflightStatus');
      if ((call.arguments as Map?)?['quick'] == true) {
        quickReads++;
        return {'app': {'versionCode': 623}};
      }
      fullReads++;
      await release.future;
      return {'capabilities': {'historicalSingingChildExitAt': fullReads}};
    });

    final quick = await bridge.quickPreflightStatus();
    expect(quick.keys, ['app']);
    expect(quickReads, 1);
    expect(fullReads, 0);
    final first = bridge.preflightStatus();
    final overlapping = bridge.preflightStatus();
    expect(identical(first, overlapping), isTrue);
    release.complete();
    expect(await overlapping, await first);
    expect(fullReads, 1);
    final fresh = await bridge.preflightStatus();
    expect((fresh['capabilities'] as Map)['historicalSingingChildExitAt'], 2);
  });

  test('a failed native probe never pins an error across retries', () async {
    var attempts = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (++attempts == 1) throw PlatformException(code: 'preflight_status');
      return {'app': {'versionCode': 623}};
    });
    await expectLater(bridge.preflightStatus(), throwsA(isA<PlatformException>()));
    expect((await bridge.preflightStatus()).keys, ['app']);
    expect(attempts, 2);
  });
}
