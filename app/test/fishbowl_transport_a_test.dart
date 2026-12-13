import 'dart:async';
import 'dart:convert';

import 'package:ai_companion_localfirst/core/fishbowl/dsh/transport.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('ai_companion/fishbowl_js');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late ChannelDshTransport host;
  final frames = <Map<String, dynamic>>[];
  final resets = <String>[];

  Future<void> send(Object message, {String method = 'message'}) async {
    final call = MethodCall(
      method,
      message is String ? message : jsonEncode(message),
    );
    await messenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(call),
      null,
    );
    await Future<void>.delayed(Duration.zero);
  }

  Future<void> waitFor(bool Function() ready) async {
    for (var n = 0; n < 100 && !ready(); n++) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    expect(ready(), isTrue);
  }

  Future<void> callback(String id, {String key = 'k', String? origin}) => send({
    'type': 'request',
    'method': 'fetch',
    'id': id,
    'data': {'__key': key, '__origin': ?origin},
  });

  Future<void> answer(String id, [Object? data]) =>
      send({'type': 'response', 'id': id, 'ok': true, 'data': data});
  Future<Object?> bg(String m, Map data, Function abort) async => 'background';
  Future<void> mode(String mode, {DshCallback? responder}) async {
    final before = frames.length;
    final result = host.request('k', 'setMode', {
      'mode': mode,
    }, callback: responder ?? bg);
    await waitFor(() => frames.length > before);
    await answer(frames[before]['id']);
    await result;
  }

  Matcher failure(String code) =>
      throwsA(isA<PlatformException>().having((e) => e.code, 'code', code));
  setUp(() {
    host = ChannelDshTransport(channel);
    frames.clear();
    resets.clear();
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'reset') {
        resets.add(call.arguments as String);
      } else {
        expect(call.method, 'send');
        frames.add(jsonDecode(call.arguments as String));
      }
      return null;
    });
  });

  tearDown(() {
    channel.setMethodCallHandler(null);
    messenger.setMockMethodCallHandler(channel, null);
  });

  test(
    'foreground request ids are distinct and cannot take over autonomous work',
    () async {
      await mode('active');
      final first = host.request('k', 'invoke', {
        '__origin': 'forged',
        '__key': 'other',
      }, callback: (_, _, _) async => 'A');
      final second = host.request(
        'k',
        'invoke',
        {},
        callback: (_, _, _) async => 'B',
      );
      await waitFor(() => frames.length == 3);
      final a = frames[1]['id'] as String, b = frames[2]['id'] as String;
      expect(a, isNot(b));
      expect(frames[1]['data'], {'__origin': a, '__key': 'k'});
      await callback('n-a', origin: a);
      expect(frames.last['data'], 'A');
      await callback('n-b', origin: b);
      expect(frames.last['data'], 'B');
      await callback('n-runner');
      expect(frames.last['data'], 'background');
      await answer(b, 2);
      await answer(a, 1);
      expect(await first, 1);
      expect(await second, 2);
      await callback('n-stale', origin: b);
      expect(frames.last['error'], 'fishbowl_stale');
      await callback('n-other', key: 'another');
      expect(frames.last['error'], 'fishbowl_stale');
    },
  );

  test(
    'heartbeats preserve in-flight polls, a mode change cancels them',
    () async {
      final joined = Completer<Future<bool> Function()>();
      final gate = Completer<void>();
      await mode(
        'active',
        responder: (_, _, abort) async {
          joined.complete(abort);
          await gate.future;
          return 'old';
        },
      );
      await callback('n-poll');
      final cancelled = await joined.future;
      await mode('active');
      expect(await cancelled(), isFalse);
      await callback('n-fresh');
      expect(frames.last['data'], 'background');
      await mode('sync');
      expect(await cancelled(), isTrue);
      gate.complete();
      await waitFor(() => frames.last['id'] == 'n-poll');
      expect(frames.last['error'], 'fishbowl_cancelled');
    },
  );

  test('node cancellation interrupts the host and drops late data', () async {
    final joined = Completer<Future<bool> Function()>();
    final gate = Completer<void>();
    await mode(
      'sync',
      responder: (_, _, abort) async {
        joined.complete(abort);
        await gate.future;
        return 'late';
      },
    );
    await callback('n-poll');
    await send({'type': 'cancel', 'id': 'n-poll'});
    expect(await (await joined.future)(), isTrue);
    gate.complete();
    await Future<void>.delayed(Duration.zero);
    expect(frames, hasLength(1));
  });

  test('unexpected disconnect fences pending writes and old origins', () async {
    await mode('active');
    final pending = host.request('k', 'invoke', {}, callback: bg);
    final failureCheck = expectLater(pending, failure('fishbowl_unknown'));
    await waitFor(() => frames.length == 2);
    final old = frames.last['id'];
    await send('k', method: 'disconnected');
    await failureCheck;
    await answer(old, 'arrived too late');
    await callback('n-orphan');
    expect(frames.last['error'], 'fishbowl_stale');
    await mode('active');
    await callback('n-old', origin: old);
    expect(frames.last['error'], 'fishbowl_stale');
    expect(frames.where((f) => f['method'] == 'invoke'), hasLength(1));
  });

  test(
    'pre-cancel sends nothing, timeout sends one cancel and no retry',
    () async {
      await expectLater(
        host.request(
          'k',
          'invoke',
          {},
          callback: bg,
          cancelled: () async => true,
        ),
        failure('fishbowl_cancelled'),
      );
      expect(frames, isEmpty);
      await expectLater(
        host.request(
          'k',
          'invoke',
          {},
          callback: bg,
          timeout: const Duration(milliseconds: 20),
        ),
        failure('fishbowl_unknown'),
      );
      expect(frames, hasLength(2));
      expect(frames.last, {'type': 'cancel', 'id': frames.first['id']});
    },
  );

  test(
    'close invalidates in-flight requests before resetting the private service',
    () async {
      final pending = host.request('k', 'invoke', {}, callback: bg);
      final failureCheck = expectLater(pending, failure('fishbowl_unknown'));
      await waitFor(() => frames.isNotEmpty);
      final closing = host.close('k');
      await failureCheck;
      await waitFor(() => frames.length == 3);
      expect(frames[1]['type'], 'cancel');
      expect(frames[2]['method'], 'close');
      await answer(frames.last['id']);
      await closing;
      expect(resets, ['k']);
    },
  );

  test(
    'errors never expose request text, exception strings or credentials',
    () async {
      await mode(
        'active',
        responder: (_, _, _) async => throw StateError('fbo_private'),
      );
      await callback('n-error');
      expect(frames.last['error'], 'fishbowl_callback');
      expect(jsonEncode(frames), isNot(contains('fbo_private')));
    },
  );
}
