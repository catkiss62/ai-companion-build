import 'dart:convert';

import 'package:ai_companion_localfirst/core/ai/chat_api_provider.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/first_channel_model.dart';
import 'package:ai_companion_localfirst/core/ai/first_channel_route.dart';
import 'package:ai_companion_localfirst/core/ai/model_profile.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:ai_companion_localfirst/features/settings/first_channel_model_list.dart';
import 'package:ai_companion_localfirst/features/settings/settings_category_pages.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _Settings extends Fake implements AppDatabase {
  final values = {
    'deepseek_model': 'Official-Future',
    'deepseek_reasoning_effort': 'max',
    'reasoning_effort': 'medium',
    'creative_work_model': 'deepseek-flash',
  };
  bool reject = false;

  @override
  Future<void> ensureReady() async {}
  @override
  Future<String?> getSetting(String key) async => values[key];
  @override
  Future<bool> setSettingsAtomically(Map<String, String> changes, {
    String? guardKey, String expectedGuardValue = '',
    Map<String, String> expectedSettings = const {},
    Object? workFence, Object? sourceGuard, Object? creativeAlbumImage,
  }) async {
    if (reject) return false;
    values.addAll(changes);
    return true;
  }

  @override
  Future<int> wakeRetryableGenerationJobs() async => 0;
  @override
  Future<int> wakeRetryablePostTurnJobs() async => 0;
}

void main() {
  test('model list preserves the configured prefix, exact case and matching key', () async {
    final targets = <String>[];
    final client = MockClient((request) async {
      targets.add('${request.url} / ${request.headers['authorization']}');
      return http.Response('{"data":[{"id":"Current"},{"id":"current"},{"id":"Current"}]}', 200);
    });
    addTearDown(client.close);
    for (final entry in const {
      SecureConfig.defaultEndpoint: 'official',
      'https://custom.example/prefix/v1/chat/completions/': 'custom',
      FirstChannelPlan.endpoint: 'plan',
    }.entries) {
      final models = await fetchFirstChannelModels(
        (endpoint: entry.key, apiKey: entry.value, model: 'manual'), client);
      expect(models, ['Current', 'current']);
    }
    await expectLater(fetchFirstChannelModels(
      (endpoint: 'https://custom.example/other', apiKey: 'invalid', model: 'manual'), client),
      throwsFormatException);
    expect(targets, [
      'https://api.deepseek.com/models / Bearer official',
      'https://custom.example/prefix/v1/models / Bearer custom',
      'https://api.minimax.cn/v1/models / Bearer plan',
    ]);
  });

  testWidgets('refresh never selects a model, stale choices stay scoped to their key', (tester) async {
    var key = 'my-key';
    var selected = 'manual';
    var offline = false;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: FirstChannelModelList(
      label: '模型',
      read: () => (apiKey: key, endpoint: FirstChannelPlan.endpoint, model: selected),
      clientFactory: () => MockClient((_) async => offline
          ? http.Response('bad', 503)
          : http.Response('{"data":[{"id":"New-ID"}]}', 200)),
      onSelected: (value) => selected = value,
    ))));
    Future<void> press(String text) async {
      await tester.tap(find.text(text));
      await tester.pumpAndSettle();
    }
    await press('从服务器获取模型');
    expect(selected, 'manual');
    await press('取消');
    offline = true;
    await press('从服务器获取模型');
    expect(find.textContaining('上次获取'), findsOneWidget);
    await press('New-ID');
    expect(selected, 'New-ID');
    key = 'new-key';
    await press('从服务器获取模型');
    expect(find.text('New-ID'), findsNothing);
    await press('取消');
    expect(selected, 'New-ID');
  });

  testWidgets('empty transferred fields inherit old settings and explicit save repairs a damaged profile', (tester) async {
    tester.view.physicalSize = const Size(540, 4800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    FlutterSecureStorage.setMockInitialValues({'deepseek_api_key': 'official-key'});
    final secure = SecureConfig.forTesting(const FlutterSecureStorage());
    await secure.writeFirstPlanRaw('{corrupt');
    final db = _Settings();
    db.values.addAll({
      'deepseek_model': '', 'model': 'Legacy-Custom',
      'deepseek_reasoning_effort': '', 'reasoning_effort': 'max',
      'creative_work_model': '', 'creative_work_effort': '',
    });
    expect(await FirstChannelModel.readEffort(db), ReasoningEffort.max);
    await tester.pumpWidget(MaterialApp(home: ModelNetworkSettingsPage(
      database: db, secureConfig: secure,
    )));
    await tester.pumpAndSettle();
    try {
      expect(find.text('记忆召回'),findsOneWidget);
      expect(find.byKey(const ValueKey('first-channel-buttons')),findsNothing);
      await tester.tap(find.text('第一通道'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('作品制作模型'));
      await tester.pumpAndSettle();
      expect(find.text('独立作品 API'), findsNothing);
      expect(find.text('作品 API Key'), findsNothing);
      expect(find.text('作品 Chat Completions 地址'), findsNothing);
      expect(await secure.readFirstPlanRaw(), '{corrupt');
      final ids = tester.widgetList<TextField>(find.byType(TextField)).map((w) => w.controller?.text);
      expect(ids, containsAll(['deepseek-flash', 'Legacy-Custom']));
      await tester.tap(find.descendant(
          of: find.byKey(const ValueKey('first-channel-buttons')), matching: find.text('保存本小节')));
      await tester.pumpAndSettle();
      expect(db.values['deepseek_reasoning_effort'], 'max');
      expect(db.values['deepseek_model'], 'Legacy-Custom');
      expect(FirstChannelPlan.decode(await secure.readFirstPlanRaw()).enabled, isFalse);
    } finally {
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('test both draft targets, save cards separately, and roll back a rejected write', (tester) async {
    const channel = MethodChannel('ai_companion/system');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async =>
        call.method == 'wakeBackgroundBrain' ? true : null);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    tester.view.physicalSize = const Size(540, 5600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    FlutterSecureStorage.setMockInitialValues({
      'deepseek_api_key': 'official-key',
      'chat_api_provider': 'aiwangyou_gemini',
      'aiwangyou_gemini_api_key': 'second-key',
      'aiwangyou_final_reply_endpoint': 'https://second.example/v1/chat/completions',
      'aiwangyou_final_reply_model': '[sale]Claude-opus',
    });
    final secure = SecureConfig.forTesting(const FlutterSecureStorage());
    final db = _Settings();
    db.values['creative_work_model'] = '';
    final calls = <String>[];
    http.Client createClient() => MockClient((request) async {
      final body = jsonDecode(utf8.decode(request.bodyBytes)) as Map;
      calls.add('${request.url.host} / ${request.headers['authorization']} / ${body['model']}');
      if (request.url.host == 'api.minimax.cn') {
        return http.Response('{"base_resp":{"status_code":2056}}', 429);
      }
      return http.Response(
        'data: {"choices":[{"delta":{"content":"323"},"finish_reason":"stop"}]}\n\ndata: [DONE]\n\n',
        200, headers: {'content-type': 'text/event-stream'});
    });
    await tester.pumpWidget(MaterialApp(home: ModelNetworkSettingsPage(
      database: db, secureConfig: secure,
      probeFactory: () => DeepSeekClient(secureConfig: secure, streamClientFactory: createClient),
    )));
    await tester.pumpAndSettle();
    Finder field(String label) => find.byWidgetPredicate(
        (w) => w is TextField && w.decoration?.labelText == label);
    Finder action(String card, String label) => find.descendant(
        of: find.byKey(ValueKey('$card-channel-buttons')), matching: find.text(label));
    Future<void> press(Finder finder) async {
      // Blinking text cursors and progress indicators can keep scheduling
      // frames. Advance the material transitions without requiring idle UI.
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();
      final buttons = find.ancestor(of: finder, matching: find.byWidgetPredicate(
          (w) => w is ButtonStyleButton));
      if (buttons.evaluate().isNotEmpty) {
        for (var i = 0; i < 50 && !tester.widget<ButtonStyleButton>(buttons.first).enabled; i++) {
          await tester.pump(const Duration(milliseconds: 20));
        }
        expect(tester.widget<ButtonStyleButton>(buttons.first).enabled, isTrue,
            reason: '按钮在上一操作后仍不可用 $finder');
      }
      if (finder.hitTestable().evaluate().isEmpty) {
        await tester.ensureVisible(finder);
        await tester.pump();
      }
      await tester.tap(finder);
      await tester.pump();
      for (var i=0; i<8; i++) {
        await tester.pump(const Duration(milliseconds: 80));
      }
    }

    String feedback(String card) {
      final finder = find.byKey(ValueKey('model-settings-feedback-$card'));
      if (finder.evaluate().isEmpty) return '';
      final text = tester.widget<Text>(finder);
      return text.data ?? text.textSpan?.toPlainText() ?? '';
    }

    Future<String> probe(String card, String button) async {
      // The mock streams and client teardown may yield to the real event loop.
      // Wait for this card's rendered receipt, not for the entire page to idle.
      await tester.runAsync(() async {
        await press(action(card, button));
        for (var i = 0; i < 150; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
          await tester.pump(const Duration(milliseconds: 16));
          final rendered = feedback(card);
          if (rendered.isNotEmpty && !rendered.contains('测试中…') &&
              action(card, button).evaluate().isNotEmpty) break;
        }
      });
      await tester.pump();
      return feedback(card);
    }

    try {
      for(final title in ['第一通道','第二通道','作品制作模型']){
        await press(find.text(title));
      }
      expect(find.text('周额度用完后允许使用积分'), findsNothing);
      await press(find.text('仅 DeepSeek 官方').first);
      await press(find.text('优先 M Plan，官方兜底').last);
      final credits = tester.widget<CheckboxListTile>(find.widgetWithText(
        CheckboxListTile, '周额度用完后允许使用积分'));
      expect(credits.value, isTrue);
      expect(tester.widget<TextField>(field('M Plan 作品模型 ID（可选）')).controller!.text, 'DeepSeek-Flash');
      await tester.enterText(field('MiniMax M Plan 订阅 Key'), 'plan-key');
      await tester.enterText(field('M Plan 模型 ID'), 'Plan-Future');
      await tester.enterText(field('第二通道模型 ID'), '[sale]Other');
      final firstReceipt = await probe('first', '分别测试两条接口');
      expect(calls, unorderedEquals([
        'api.deepseek.com / Bearer official-key / Official-Future',
        'api.minimax.cn / Bearer plan-key / Plan-Future',
      ]));
      expect(firstReceipt, matches(RegExp(r'DeepSeek\s+连接通过')),
          reason: '实际第一通道测试回执 $firstReceipt');
      expect(firstReceipt, matches(RegExp(r'M Plan[^\n]*2056')),
          reason: '实际订阅测试回执 $firstReceipt');
      expect(await secure.readFirstPlanRaw(), isNull);
      await press(action('first', '保存本小节'));
      final first = await FirstChannelPlan.read(secure);
      expect(first.active, isTrue);
      expect(first.model, 'Plan-Future');
      expect(first.workModel, 'DeepSeek-Flash');
      expect(await secure.readAiWangYouModel(), '[sale]Claude-opus');
      expect(db.values['reasoning_effort'], 'medium');

      final secondReceipt = await probe('second', '连接测试');
      expect(calls.last, 'second.example / Bearer second-key / [sale]Other');
      expect(secondReceipt, contains('正文连接通过'), reason: '实际第二通道测试回执 $secondReceipt');
      expect(calls, hasLength(3));
      await press(action('second', '保存本小节'));
      expect(await secure.readAiWangYouModel(), '[sale]Other');
      expect(db.values['deepseek_reasoning_effort'], 'max');
      await press(find.text('启用第二通道'));
      await press(action('second', '保存本小节'));
      expect(await secure.readChatProvider(), ChatApiProvider.deepSeek);
      expect(await secure.readAiWangYouModel(), '[sale]Other');

      await tester.enterText(field('M Plan 模型 ID'), 'new-unsaved');
      await tester.enterText(field('M Plan 作品模型 ID（可选）'), '');
      await press(action('work', '保存本小节'));
      final updated = await FirstChannelPlan.read(secure);
      expect(updated.model, 'Plan-Future');
      expect(updated.workModel, isEmpty);
      db.reject = true;
      await tester.enterText(field('DeepSeek API Key（必填）'), 'must-rollback');
      await press(action('first', '保存本小节'));
      expect(await secure.readDeepSeekApiKey(), 'official-key');
      expect(await secure.readFirstPlanRaw(), updated.encode());
      db.reject = false;
      await press(action('first', '保存本小节'));
      expect((await FirstChannelPlan.read(secure)).workModel, isEmpty);
    } finally {
      await tester.pumpWidget(const SizedBox());
    }
  });
}
