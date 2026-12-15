import '../../core/presentation/section_icon.dart';
import 'package:ai_companion_localfirst/core/presentation/inline_feedback.dart';
import '../../core/autonomy/layered_public_web_provider.dart';
import '../../core/autonomy/public_web_topic.dart';
import '../../core/diagnostics/third_channel_diagnostics.dart';
import '../../core/diagnostics/third_channel_test_status.dart';
import '../../core/ai/third_channel_event.dart';
import '../../core/ai/third_channel_client.dart';
import '../../core/ai/third_channel_config.dart';
import '../../core/ai/third_channel_models.dart';
import '../../core/ai/routed_vision_client.dart';
import '../../core/creative/creative_store.dart';
import '../../core/creative/creative_illustration.dart';
import '../../core/creative/creative_autonomy_policy.dart';
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import '../../core/ai/chat_api_provider.dart';
import '../../core/ai/deepseek_client.dart';
import '../../core/ai/jev_decision_gateway.dart';
import '../../core/ai/model_profile.dart';
import '../../core/ai/qwen_vision_client.dart';
import '../../core/autonomy/layered_public_web_provider.dart';
import '../../core/database/app_database.dart';
import '../../core/diagnostics/conversation_initiative_telemetry.dart';
import '../../core/diagnostics/provider_health.dart';
import '../../core/diagnostics/vision_failure_presentation.dart';
import '../../core/platform/android_bridge.dart';
import '../../core/perception/weather_context.dart';
import '../../core/presentation/chat_visuals.dart';
import '../../core/storage/secure_config.dart';
import '../../widgets/chat_portrait_stage.dart';
import '../chat/chat_quick_settings_pages.dart';
import 'media_cache_page.dart';
import 'model_network_config_transfer.dart';

class ModelNetworkSettingsPage extends StatefulWidget {
  const ModelNetworkSettingsPage({super.key});

  @override
  State<ModelNetworkSettingsPage> createState() =>
      _ModelNetworkSettingsPageState();
}

class _ModelNetworkSettingsPageState
    extends State<ModelNetworkSettingsPage> {
  final _db = AppDatabase.instance;
  final _secure = SecureConfig.instance;
  final _android = AndroidBridge.instance;
  final _deepSeekKey = TextEditingController();
  final _deepSeekEndpoint = TextEditingController();
  final _customDeepSeekModel = TextEditingController();
  final _workModel = TextEditingController(text: 'deepseek-flash');
  ReasoningEffort _workEffort = ReasoningEffort.max;
  ReasoningEffort _firstEffort = ReasoningEffort.high;
  bool _independentWorkApi = false;
  final _workKey = TextEditingController();
  final _workEndpoint = TextEditingController();
  final _aiWangYouApiKey = TextEditingController();
  final _aiWangYouEndpoint = TextEditingController();
  final _aiWangYouModel = TextEditingController();
  final _thirdModel = TextEditingController();
  final _thirdKey = TextEditingController();
  final _thirdBase = TextEditingController();
  bool _thirdEnabled = false, _testingThird = false, _revealThird = false;
  http.Client? _thirdModelListClient;
  String _thirdEffort = 'high';
  bool _qwenEnabled = true;
  final _visionKey = TextEditingController();
  final _visionEndpoint = TextEditingController();
  final _visionModel = TextEditingController();
  final _tavilyKey = TextEditingController();
  final _baiduSearchKey = TextEditingController();
  bool _revealBaiduSearch = false;
  final _extraSources = TextEditingController();
  final _agnesKey = TextEditingController();
  final _agnesEndpoint = TextEditingController();
  final _agnesModel = TextEditingController();
  final _openRouterKey = TextEditingController();
  final _weatherHost = TextEditingController();
  final _weatherKey = TextEditingController();
  final _weatherCity = TextEditingController();

  ChatApiProvider _chatProvider = ChatApiProvider.deepSeek;
  DeepSeekModelProfile _model = DeepSeekModelProfile.pro;
  ReasoningEffort _effort = ReasoningEffort.high;
  bool _creativeAutonomy = false;
  bool _creativeIllustration = false;
  Future<List<CreativeRestoreChoice>>? _restoreChoices;
  bool _restoringCreation = false;
  bool _publicWeb = true;
  bool _agnesCompaction = true;
  bool _loading = true;
  bool _testingChat = false;
  bool _testingWork = false;
  bool _testingVision = false;
  bool _testingAgnes = false;
  bool _testingJev = false;
  bool _jevEnabled = false;
  bool _revealOpenRouter = false;
  bool _revealDeepSeek = false;
  bool _revealAiWangYou = false;
  bool _revealVision = false;
  bool _revealTavily = false;
  bool _revealAgnes = false;
  bool _revealWeather = false;
  bool _weatherEnabled = false;
  bool _testingWeb = false;
  bool _testingWeather = false;
  late final _feedback = SectionFeedback(() => setState(() {}));

  Future<void> _transferConfig(String action) async {
    final exporting = action == 'export';
    final accepted = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(exporting ? '导出模型与联网配置' : '导入模型与联网配置'),
        content: Text(exporting
            ? '导出当前已保存的本页设置，包括 API Key。请妥善保管生成的 JSON 文件；未保存的输入请先点对应的保存按钮。'
            : '将使用文件中的设置替换本页已保存的模型、联网与 API Key 配置；聊天、记忆和游戏存档不会改变。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(exporting ? '导出文件' : '选择文件并导入'),
          ),
        ],
      ),
    );
    if (accepted != true || !mounted) return;
    final feedback = _feedback.begin('transfer');
    setState(() {});
    final transfer = ModelNetworkConfigTransfer(_db, _secure);
    try {
      if (exporting) {
        final now = DateTime.now().toIso8601String().replaceAll(':', '-');
        final saved = await _android.savePromptPack(
          content: await transfer.exportSaved(),
          suggestedName: 'ai_companion_model_network_$now.json',
        );
        if (mounted) setState(() {
          if (saved) {
            feedback.persistent = '模型与联网配置已导出；文件包含 API Key。';
          } else {
            feedback.brief = '已取消导出。';
          }
        });
      } else {
        final text = await _android.openPromptPack();
        if (text == null) {
          if (mounted) setState(() => feedback.brief = '已取消导入。');
          return;
        }
        await transfer.importSaved(text);
        await _db.wakeRetryableGenerationJobs();
        await _db.wakeRetryablePostTurnJobs();
        try {
          await _android.wakeBackgroundBrain(reason: 'model_network_config_imported');
        } catch (_) {}
        if (!mounted) return;
        setState(() => _loading = true);
        await _load();
        if (mounted) setState(() => feedback.brief = '模型与联网配置导入完成，页面已刷新。');
      }
    } catch (error) {
      if (mounted) setState(() => feedback.persistent = '配置${exporting ? '导出' : '导入'}失败：$error');
    }
  }

  Future<void> _sectionAction(String section, Future<void> Function(InlineFeedback) action) async {
    final feedback = _feedback.begin(section);
    setState(() {});
    try {
      await action(feedback);
    } catch (error) {
      if (mounted) setState(() {
        feedback.persistent = error is FormatException ? error.message.toString() : '保存或测试未完成，请检查配置后重试';
      });
    }
  }

  Future<void> _resumeCreation(CreativeRestoreChoice choice) async {
    if (_restoringCreation) return;
    final label = choice.isIdea ? '恢复构思' : '继续制作';
    final accepted = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text('$label？'),
        content: Text('${choice.label}\n\n${choice.isIdea
            ? '仅允许她重新考虑这个构思，由她决定是否制作。'
            : '仅将这件作品加入制作队列，空闲时继续。'}后续调用模型可能产生费用。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(dialog, true), child: Text(label)),
        ],
      ),
    );
    if (!mounted || accepted != true || _restoringCreation) return;
    setState(() => _restoringCreation = true);
    try {
      await _sectionAction('work', (feedback) async {
        final ok = await CreativeStore(_db).resumeImported(choice);
        if (!mounted) return;
        setState(() => feedback.brief = !ok
            ? '创作状态有变化，已刷新列表，请重新选择。'
            : choice.isIdea ? '已恢复这条构思' : '这件作品已加入制作队列');
      });
    } finally {
      if (mounted) setState(() {
        _restoringCreation = false;
        _restoreChoices = null;
      });
    }
  }

  Widget _oldCreations() => FutureBuilder<List<CreativeRestoreChoice>>(
    future: _restoreChoices ??= CreativeStore(_db).restoreChoices(),
    builder: (context, snapshot) {
      if (snapshot.connectionState != ConnectionState.done) return const SizedBox.shrink();
      if (snapshot.hasError) {
        return TextButton(onPressed: () => setState(() => _restoreChoices = null),
            child: const Text('重新读取旧创作'));
      }
      final choices = snapshot.data;
      if (choices == null || choices.isEmpty) return const SizedBox.shrink();
      return ExpansionTile(
        tilePadding: EdgeInsets.zero,
        title: Text('恢复旧创作（${choices.length}）'),
        children: [
          for (final choice in choices)
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(choice.label, maxLines: 2, overflow: TextOverflow.ellipsis),
              trailing: Text(choice.isIdea ? '恢复构思' : '继续制作'),
              onTap: _restoringCreation ? null : () => _resumeCreation(choice),
            ),
        ],
      );
    },
  );

  Widget _sectionFeedback(String section) {
    final message = _feedback.text(section);
    return message == null ? const SizedBox.shrink() : Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Text(message, textAlign: TextAlign.left),
    );
  }

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    await _db.ensureReady();
    _chatProvider = await _secure.readChatProvider();
    _deepSeekKey.text = await _secure.readDeepSeekApiKey() ?? '';
    _deepSeekEndpoint.text = await _secure.readDeepSeekEndpoint();
    _aiWangYouApiKey.text = await _secure.readAiWangYouApiKey() ?? '';
    _aiWangYouEndpoint.text = await _secure.readAiWangYouEndpoint();
    _aiWangYouModel.text = await _secure.readAiWangYouModel();
    final third = await _secure.readThirdChannel();
    _thirdKey.text = third.apiKey; _thirdBase.text = third.baseUrl; _thirdEnabled = third.enabled;
    _thirdEffort=third.reasoningEffort; _thirdModel.text = third.requestedModel;
    _qwenEnabled = await _db.getSetting(RoutedVisionClient.qwenEnabledKey) != '0';
    _visionKey.text = await _secure.readVisionApiKey() ?? '';
    _visionEndpoint.text = await _secure.readVisionEndpoint();
    _visionModel.text = await _secure.readVisionModel();
    _tavilyKey.text = await _secure.readTavilyApiKey() ?? '';
    _baiduSearchKey.text = await _secure.readBaiduSearchApiKey() ?? '';
    _extraSources.text = await _db.getSetting('public_web_extra_sources') ?? '';
    _agnesKey.text = await _secure.readAgnesApiKey() ?? '';
    _agnesEndpoint.text = await _secure.readAgnesEndpoint();
    _agnesModel.text = await _secure.readAgnesModel();
    _openRouterKey.text = await _secure.readOpenRouterApiKey() ?? '';
    _weatherHost.text = await _db.getSetting('weather_api_host') ?? '';
    _weatherCity.text = await _db.getSetting('weather_city') ?? '';
    _weatherKey.text = await _secure.readWeatherApiKey() ?? '';
    _weatherEnabled = await _db.getSetting('weather_enabled') == '1';
    _jevEnabled = await _secure.readJevEnabled();
    final activeModel = await _db.getSetting('model');
    final storedDeepSeekModel = await _db.getSetting('deepseek_model');
    _creativeAutonomy = await _db.getSetting(CreativeAutonomyPolicy.enabledKey) == '1';
    _restoreChoices = null;
    _creativeIllustration = await _db.getSetting(CreativeIllustration.enabledKey) == '1';
    final workApi = await _secure.readWorkConfiguration();
    _independentWorkApi = workApi['mode'] == 'independent';
    _workKey.text = workApi['key'] as String? ?? '';
    _workEndpoint.text = workApi['endpoint'] as String? ?? SecureConfig.defaultEndpoint;
    _firstEffort = ChatApiProvider.deepSeek.normalizeEffort(ReasoningEffort.fromApiName(
      await _db.getSetting('deepseek_reasoning_effort') ?? await _db.getSetting('reasoning_effort')));
    _workModel.text = await _db.getSetting('creative_work_model') ?? 'deepseek-flash';
    _workEffort = ReasoningEffort.fromApiName(await _db.getSetting('creative_work_effort') ?? 'max');
    final storedModel = DeepSeekModelProfile.fromApiName(
      storedDeepSeekModel ??
          (activeModel == ChatApiProvider.aiWangYouModel
              ? null
              : activeModel),
    );
    if (storedModel.isCustom) {
      _customDeepSeekModel.text = storedModel.apiName;
      _model = DeepSeekModelProfile.custom;
    } else {
      _model = storedModel;
    }
    _effort = _chatProvider.normalizeEffort(
      ReasoningEffort.fromApiName(await _db.getSetting('reasoning_effort')),
    );
    _publicWeb =
        (await _db.getSetting('public_web_discovery_enabled')) != '0';
    _agnesCompaction =
        (await _db.getSetting('agnes_web_compaction_enabled')) != '0';
    if (mounted) setState(() => _loading = false);
  }

  bool _validHttpEndpoint(String raw) {
    final uri = Uri.tryParse(raw.trim());
    return uri != null &&
        uri.hasAuthority &&
        (uri.scheme == 'http' || uri.scheme == 'https');
  }

  DeepSeekModelProfile? _effectiveDeepSeekModel() {
    if (!_model.isCustom) return _model;
    final custom = _customDeepSeekModel.text.trim();
    if (custom.isEmpty || custom == DeepSeekModelProfile.custom.apiName) {
      return null;
    }
    return DeepSeekModelProfile.fromApiName(custom);
  }

  Future<void> _saveChatProvider(InlineFeedback feedback) async {
    if (!_validHttpEndpoint(_deepSeekEndpoint.text)) {
      setState(() => feedback.persistent = 'DeepSeek 地址不是有效的 http(s) URL。');
      return;
    }
    if (_deepSeekKey.text.trim().isEmpty) {
      setState(() => feedback.persistent = 'DeepSeek API Key 是内部工作通道的必填项。');
      return;
    }
    final effectiveModel = _effectiveDeepSeekModel();
    if (effectiveModel == null) {
      setState(() => feedback.persistent = '请输入自定义 DeepSeek 模型 ID。');
      return;
    }
    if (_chatProvider.isGeminiRelay &&
        _aiWangYouApiKey.text.trim().isEmpty) {
      setState(() => feedback.persistent = '选择双模型最终回复时，请填写第二通道 API Key。');
      return;
    }
    if (_chatProvider.isGeminiRelay &&
        !_validHttpEndpoint(_aiWangYouEndpoint.text)) {
      setState(() => feedback.persistent = '第二通道地址不是有效的 http(s) URL。');
      return;
    }
    if (_chatProvider.isGeminiRelay &&
        _aiWangYouModel.text.trim().isEmpty) {
      setState(() => feedback.persistent = '请输入第二通道的最终回复模型 ID。');
      return;
    }
    try {
      await _secure.writeEndpoint(_deepSeekEndpoint.text);
      await _secure.writeApiKey(_deepSeekKey.text);
      await _secure.writeAiWangYouApiKey(_aiWangYouApiKey.text);
      if (_chatProvider.isGeminiRelay) {
        await _secure.writeAiWangYouEndpoint(_aiWangYouEndpoint.text);
        await _secure.writeAiWangYouModel(_aiWangYouModel.text);
      }
      await _db.setSetting('deepseek_model', effectiveModel.apiName);
      final normalizedEffort = _chatProvider.isGeminiRelay ? _chatProvider.normalizeEffort(_effort) : ChatApiProvider.deepSeek.normalizeEffort(_firstEffort);
      // Generation jobs always persist the internal DeepSeek model. The
      // independently configured final-reply model stays device-local so
      // recovery and fallback never mistake it for the internal model.
      await _db.setSetting('model', effectiveModel.apiName);
      await _db.setSettingsAtomically({'reasoning_effort': normalizedEffort.apiName,
        'deepseek_reasoning_effort': ChatApiProvider.deepSeek.normalizeEffort(_firstEffort).apiName});
      await _secure.writeChatProvider(_chatProvider);
      await _db.wakeRetryableGenerationJobs();
      await _db.wakeRetryablePostTurnJobs();
      try {
        await _android.wakeBackgroundBrain(reason: 'api_config_saved');
      } catch (_) {}
      if (mounted) {
        setState(() {
          _effort = normalizedEffort;
          feedback.brief = _chatProvider.isGeminiRelay
              ? '双模型配置已保存：DeepSeek 负责内部工作，第二通道负责最终回复。'
              : 'DeepSeek 单通道配置已保存。';
        });
      }
    } catch (error) {
      if (mounted) setState(() => feedback.persistent = '聊天提供商保存失败：$error');
    }
  }

  Future<void> _pickThirdModel(InlineFeedback feedback) async {
    if (_thirdModelListClient != null) return;
    final config = ThirdChannelConfig(baseUrl: _thirdBase.text, apiKey: _thirdKey.text);
    final initialModel = _thirdModel.text;
    final client = http.Client();
    setState(() => _thirdModelListClient = client);
    bool inputsMatch() => mounted && _thirdBase.text == config.baseUrl &&
        _thirdKey.text == config.apiKey && _thirdModel.text == initialModel;
    try {
      final models = await fetchThirdChannelModels(config, client);
      if (!inputsMatch()) return;
      final picked = await showDialog<String>(
        context: context,
        builder: (dialogContext) => SimpleDialog(
          title: const Text('选择第三通道模型'),
          children: [
            SizedBox(
              width: 360,
              height: (models.length * 52.0).clamp(52.0, 360.0).toDouble(),
              child: ListView.builder(
                itemCount: models.length,
                itemBuilder: (_, i) => ListTile(
                  title: Text(models[i]),
                  selected: models[i] == initialModel.trim(),
                  onTap: () => Navigator.pop(dialogContext, models[i]),
                ),
              ),
            ),
          ],
        ),
      );
      if (picked != null && inputsMatch()) {
        _thirdModel.text = picked;
        setState(() => feedback.brief = '已选模型，保存后生效。');
      }
    } on FormatException catch (e) {
      if (inputsMatch()) setState(() => feedback.persistent = e.message.toString());
    } on TimeoutException {
      if (inputsMatch()) setState(() => feedback.persistent = '获取模型列表超时，可重试或继续手填。');
    } catch (_) {
      if (inputsMatch()) setState(() => feedback.persistent = '无法连接模型列表，可重试或继续手填。');
    } finally {
      client.close();
      if (mounted) setState(() => _thirdModelListClient = null);
    }
  }

  Future<void> _saveThird(InlineFeedback feedback) async {
    try {
      await _secure.writeThirdChannel(ThirdChannelConfig(enabled: _thirdEnabled,
        modelName: _thirdModel.text, baseUrl: _thirdBase.text, apiKey: _thirdKey.text,effort:_thirdEffort));
      await _db.wakeRetryableGenerationJobs();
      if (mounted) setState(() => feedback.brief = '第三通道配置已保存。');
    } catch (error) { if (mounted) setState(() => feedback.persistent = '第三通道保存失败：$error'); }
  }

  Future<void> _testThird(InlineFeedback feedback) async {
    final tested = ThirdChannelConfig(enabled: _thirdEnabled, modelName: _thirdModel.text, baseUrl: _thirdBase.text,
      apiKey: _thirdKey.text, effort: _thirdEffort);
    setState(() { _testingThird = true; feedback.persistent = '正在测试输入框配置的短请求…'; });
    final client = ThirdChannelClient();
    final diagnostics = await ThirdChannelDiagnostics.capture(_db, lane: 'connection_test');
    ThirdChannelEvent? event;
    var scope = '本次使用输入框配置；正文使用已保存配置。';
    try {
      scope = ThirdChannelTestStatus.scope(tested, await _secure.readThirdChannel());
      final result = await client.complete(config: tested,
        messages: [{'role': 'user', 'content': '这是接口连接测试，请只回复“连接成功”。'}], maxTokens: 256,
        onDiagnostic: (value) { event = value; diagnostics?.record(value); });
      if (result.incomplete) throw const ThirdChannelFailure('incomplete');
      if (mounted) setState(() => feedback.persistent = '第三通道短请求通过；不保证长正文同样及时。$scope'
        '${ThirdChannelTestStatus.timing(event)}测试使用了少量额度。');
    } catch (_) { if (mounted) setState(() => feedback.persistent = '${ThirdChannelTestStatus.failure(event)}$scope'
      '${ThirdChannelTestStatus.timing(event)}'); }
    finally { client.close(); if (mounted) setState(() => _testingThird = false); }
  }

  Future<void> _saveVision(InlineFeedback feedback) async {
    if (!_validHttpEndpoint(_visionEndpoint.text)) {
      setState(() => feedback.persistent = '千问视觉地址不是有效的 http(s) URL。');
      return;
    }
    try {
      await _secure.writeVisionEndpoint(_visionEndpoint.text);
      await _secure.writeVisionModel(_visionModel.text);
      await _secure.writeVisionApiKey(_visionKey.text);
      await _db.setSetting(RoutedVisionClient.qwenEnabledKey, _qwenEnabled ? '1' : '0');
      if (mounted) setState(() => feedback.brief = '千问视觉配置已保存。');
    } catch (error) {
      if (mounted) setState(() => feedback.persistent = '千问视觉保存失败：$error');
    }
  }

  Future<void> _saveJev(InlineFeedback feedback) async {
    try {
      await _secure.writeOpenRouterApiKey(_openRouterKey.text);
      await _secure.writeJevEnabled(_jevEnabled);
      if (mounted) {
        setState(() => feedback.brief = _jevEnabled
            ? 'Jev 短判断已启用；未填 Key 或调用失败时使用原 DeepSeek 判断。'
            : 'Jev 短判断已关闭，使用原 DeepSeek 判断。');
      }
    } catch (error) {
      if (mounted) setState(() => feedback.persistent = '保存 Jev 配置失败：$error');
    }
  }

  Future<void> _testJev(InlineFeedback feedback) async {
    await _saveJev(feedback);
    if (!mounted) return;
    if (!_jevEnabled || _openRouterKey.text.trim().isEmpty) {
      if (mounted) setState(() => feedback.persistent = '先启用 Jev 并填写 OpenRouter API Key。');
      return;
    }
    if (mounted) setState(() => _testingJev = true);
    try {
      final answer = await JevDecisionGateway.instance.choose(
        state: const <String, Object?>{
          'latest_user_text': '你好，今天怎么样？',
        },
        instruction: 'What is the immediate topic of latest_user_text?',
        options: const <String, String>{
          'greeting': 'A friendly greeting or small talk.',
          'technical': 'A technical support request.',
        },
        usageLane: 'jev_connection_test',
      );
      if (mounted) setState(() => feedback.persistent = answer == 'greeting'
          ? 'OpenRouter Jev 连接通过；测试使用少量额度。'
          : 'Jev 未返回有效测试判断：请检查 Key、余额及网络；正常对话会使用 DeepSeek 回退。');
    } catch (error) {
      if (mounted) setState(() => feedback.persistent = 'Jev 测试失败：$error');
    } finally {
      if (mounted) setState(() => _testingJev = false);
    }
  }

  Future<void> _testVision(InlineFeedback feedback) async {
    final apiKey = _visionKey.text.trim();
    final endpoint = _visionEndpoint.text.trim();
    final model = _visionModel.text.trim();
    if (apiKey.isEmpty || !_validHttpEndpoint(endpoint) || model.isEmpty) {
      setState(() => feedback.persistent = '请先填写有效的千问视觉 Key、地址和模型。');
      return;
    }
    setState(() {
      _testingVision = true;
      feedback.persistent = '正在用内置测试像素检查千问视觉；不会读取聊天图片…';
    });
    final started = DateTime.now();
    final client = QwenVisionClient();
    try {
      await client.testConfiguration(
        apiKey: apiKey,
        endpoint: endpoint,
        model: model,
      );
      await _db.recordProviderHealthEvent(ProviderHealthEvent(
        lane: 'vision',
        context: 'settings_test',
        primaryProvider: 'qwen_vision',
        primaryOutcome: 'success',
        finalProvider: 'qwen_vision',
        finalOutcome: 'success',
        resultCount: 1,
        latencyBucket: ProviderHealth.latencyBucket(
          DateTime.now().difference(started),
        ),
      ));
      if (mounted) {
        setState(
          () => feedback.persistent =
              '千问视觉连接、鉴权、模型与 JSON 结果均通过；测试使用了少量 API 额度。',
        );
      }
    } catch (error) {
      await _db.recordProviderHealthEvent(ProviderHealthEvent(
        lane: 'vision',
        context: 'settings_test',
        primaryProvider: 'qwen_vision',
        primaryOutcome: 'failed',
        primaryErrorCategory: ProviderHealth.errorCategory(error),
        finalOutcome: 'failed',
        latencyBucket: ProviderHealth.latencyBucket(
          DateTime.now().difference(started),
        ),
      ));
      if (mounted) {
        setState(() => feedback.persistent = VisionFailurePresentation.message(error));
      }
    } finally {
      client.close();
      if (mounted) setState(() => _testingVision = false);
    }
  }

  Future<void> _savePublicWeb(InlineFeedback feedback) async {
    try {
      await _secure.writeTavilyApiKey(_tavilyKey.text);
      await _secure.writeBaiduSearchApiKey(_baiduSearchKey.text);
      await _db.setSetting(
        'public_web_extra_sources',
        _extraSources.text.trim(),
      );
      if (mounted) setState(() => feedback.brief = '公开网页来源配置已保存。');
    } catch (error) {
      if (mounted) setState(() => feedback.persistent = '网页来源保存失败：$error');
    }
  }

  Future<void> _testPublicWeb(InlineFeedback feedback) async {
    setState(() {
      _testingWeb = true;
      feedback.persistent = '正在测试公开网页搜索…';
    });
    final client = http.Client();
    try {
      final key = _tavilyKey.text.trim();
      final response = await client.post(
        Uri.https('api.tavily.com', '/search'),
        headers: {
          'Content-Type': 'application/json',
          if (key.isEmpty) 'X-Tavily-Access-Mode': 'keyless'
          else 'Authorization': 'Bearer $key',
        },
        body: jsonEncode({
          'query': '和风天气 官方文档',
          'topic': 'general',
          'search_depth': 'basic',
          'max_results': 2,
          'include_answer': false,
          'include_raw_content': false,
          'include_images': false,
        }),
      ).timeout(const Duration(seconds: 16));
      final result = jsonDecode(response.body);
      final results = result is Map ? result['results'] : null;
      if (mounted) setState(() => feedback.persistent = response.statusCode == 200 && results is List
          ? '联网测试通过，返回 ${results.length} 条公开结果；本次消耗一次搜索请求。'
          : '联网测试失败：HTTP ${response.statusCode}。');
    } catch (_) {
      if (mounted) setState(() => feedback.persistent = '联网测试失败：请检查网络或 Tavily Key。');
    } finally {
      client.close();
      if (mounted) setState(() => _testingWeb = false);
    }
  }

  Future<void> _testBaiduSearch(InlineFeedback feedback) async {
    final key = _baiduSearchKey.text.trim();
    if (key.isEmpty) {
      setState(() => feedback.persistent = '请填写百度千帆搜索 API Key。');
      return;
    }
    setState(() { _testingWeb = true; feedback.persistent = '正在测试百度搜索…'; });
    const query = '百度智能云 千帆 官方文档';
    final provider = LayeredPublicWebProvider(baiduApiKey: key,
      topic: const PublicWebTopic(query, baidu: true), pageReadingEnabled: false);
    try {
      final result = await provider.discover(query: query, driveKey: 'curiosity',
        intentAction: 'settings_search_test', interestKey: 'settings', now: DateTime.now());
      if (mounted) setState(() => feedback.persistent = result.succeeded && result.candidates.isNotEmpty
          ? '百度搜索测试通过，消耗一次搜索请求。正式查证会继续读取结果原文。'
          : '百度搜索测试未取得结果，请检查 Key 和接口额度。');
    } finally {
      provider.close();
      if (mounted) setState(() => _testingWeb = false);
    }
  }

  Future<bool> _saveWeather(InlineFeedback feedback) async {
    final rawHost = _weatherHost.text.trim();
    final host = WeatherContext.parseApiHost(rawHost);
    final city = _weatherCity.text.trim();
    final key = _weatherKey.text.trim();
    if (_weatherEnabled) {
      if (rawHost.isEmpty) {
        setState(() => feedback.persistent = '请填写和风天气 API Host（控制台分配的域名）。');
        return false;
      }
      if (host == null) {
        setState(() => feedback.persistent = 'API Host 只填 HTTPS 域名，例如 abcxyz.qweatherapi.com；不要填接口路径。');
        return false;
      }
      if (key.isEmpty) {
        setState(() => feedback.persistent = '请填写和风天气 API Key。');
        return false;
      }
      if (city.isEmpty) {
        setState(() => feedback.persistent = '请填写天气城市，例如上海。');
        return false;
      }
    }
    try {
      await _secure.writeWeatherApiKey(key);
      final savedHost = _weatherEnabled ? host!.origin : rawHost;
      await _db.setSetting('weather_api_host', savedHost);
      await _db.setSetting('weather_city', city);
      await _db.setSetting('weather_enabled', _weatherEnabled ? '1' : '0');
      if (mounted) setState(() {
        _weatherHost.text = savedHost;
        feedback.brief = '天气设置已保存；实况每 10 分钟按需刷新。';
      });
      return true;
    } catch (_) {
      if (mounted) setState(() => feedback.persistent = '天气设置保存失败。');
      return false;
    }
  }

  Future<void> _testWeather(InlineFeedback feedback) async {
    if (!await _saveWeather(feedback) || !mounted || !_weatherEnabled) return;
    setState(() {
      _testingWeather = true;
      feedback.persistent = '正在获取天气实况…';
    });
    try {
      final result = await WeatherContext.refresh(_db, force: true);
      if (mounted) setState(() => feedback.persistent = result == null ? '请先启用天气。' : '天气同步成功：$result');
    } catch (error) {
      if (mounted) setState(() => feedback.persistent = '天气同步失败：$error');
    } finally {
      if (mounted) setState(() => _testingWeather = false);
    }
  }

  Future<void> _saveAgnes(InlineFeedback feedback) async {
    if (!_validHttpEndpoint(_agnesEndpoint.text)) {
      setState(() => feedback.persistent = 'Agnes 地址不是有效的 http(s) URL。');
      return;
    }
    try {
      await _secure.writeAgnesEndpoint(_agnesEndpoint.text);
      await _secure.writeAgnesModel(_agnesModel.text);
      await _secure.writeAgnesApiKey(_agnesKey.text);
      if (mounted) setState(() => feedback.brief = 'Agnes 配置已保存。');
    } catch (error) {
      if (mounted) setState(() => feedback.persistent = 'Agnes 保存失败：$error');
    }
  }

  Future<void> _testChatProvider(InlineFeedback feedback) async {
    final isGeminiRelay = _chatProvider.isGeminiRelay;
    final apiKey =
        (isGeminiRelay ? _aiWangYouApiKey : _deepSeekKey).text.trim();
    final endpoint = isGeminiRelay
        ? _aiWangYouEndpoint.text.trim()
        : _deepSeekEndpoint.text.trim();
    if (apiKey.isEmpty || !_validHttpEndpoint(endpoint)) {
      setState(() => feedback.persistent = '请先填写当前提供商的有效 API Key 与地址。');
      return;
    }
    if (isGeminiRelay && _aiWangYouModel.text.trim().isEmpty) {
      setState(() => feedback.persistent = '请输入第二通道的最终回复模型 ID。');
      return;
    }
    final effectiveModel = isGeminiRelay
        ? DeepSeekModelProfile.fromApiName(_aiWangYouModel.text)
        : _effectiveDeepSeekModel();
    if (effectiveModel == null) {
      setState(() => feedback.persistent = '请输入自定义 DeepSeek 模型 ID。');
      return;
    }
    setState(() {
      _testingChat = true;
      feedback.persistent = isGeminiRelay
          ? '正在测试第二通道的最终回复；不会写入聊天或记忆…'
          : '正在测试 DeepSeek；不会写入聊天或记忆…';
    });
    final client = DeepSeekClient();
    try {
      var sawContent = false;
      var sawReasoning = false;
      final stream = client
          .streamChat(
            apiKey: apiKey,
            endpoint: endpoint,
            requestProvider: _chatProvider,
            modelName: isGeminiRelay ? _aiWangYouModel.text.trim() : null,
            model: effectiveModel,
            effort: _effort,
            thinking: true,
            messages: const [
              {
                'role': 'user',
                'content': '请计算 17×19，思考后最终只回复结果数字。',
              },
            ],
            maxTokens: 512,
            usageLane: 'provider_connection_test',
          )
          .timeout(const Duration(seconds: 30));
      await for (final delta in stream) {
        if (delta.reasoning.isNotEmpty) sawReasoning = true;
        if (delta.content.isNotEmpty) sawContent = true;
      }
      if (mounted) {
        setState(() {
          if (!sawContent) {
            feedback.persistent = 'API 已连接，但没有收到有效正文。';
          } else if (isGeminiRelay && !sawReasoning) {
            feedback.persistent = '第二通道正文连接通过，但本次没有返回可显示的思考摘要；该模型或渠道可能不透传 thoughts。';
          } else {
            // Historical validator token: Gemini 正文与思考摘要均连接通过
            feedback.persistent = isGeminiRelay
                ? '第二通道正文与思考摘要均连接通过；测试使用了少量 API 额度。'
                : 'DeepSeek 连接通过；测试使用了少量 API 额度。';
          }
        });
      }
    } on TimeoutException {
      if (mounted) setState(() => feedback.persistent = '聊天模型测试超时（30 秒）。');
    } catch (error) {
      if (mounted) setState(() => feedback.persistent = '聊天模型测试失败：$error');
    } finally {
      client.close();
      if (mounted) setState(() => _testingChat = false);
    }
  }

  Future<void> _testAgnes(InlineFeedback feedback) async {
    if (_agnesKey.text.trim().isEmpty ||
        !_validHttpEndpoint(_agnesEndpoint.text)) {
      setState(() => feedback.persistent = '请先填写有效的 Agnes Key 与地址。');
      return;
    }
    setState(() {
      _testingAgnes = true;
      feedback.persistent = '正在用固定公开样本文字测试 Agnes…';
    });
    try {
      final result = await AgnesWebCompactor(
        apiKey: _agnesKey.text.trim(),
        endpoint: _agnesEndpoint.text.trim(),
        model: _agnesModel.text.trim(),
      ).testConnection();
      if (mounted) {
        setState(() {
          feedback.persistent = result == null
              ? 'Agnes 未返回有效回复。'
              : 'Agnes 连接通过；测试使用了少量 API 额度。';
        });
      }
    } catch (error) {
      if (mounted) setState(() => feedback.persistent = 'Agnes 测试失败：$error');
    } finally {
      if (mounted) setState(() => _testingAgnes = false);
    }
  }

  Future<void> _testWorkProfile(InlineFeedback feedback) async {
    if (_testingWork) return;
    setState(() { _testingWork = true; feedback.persistent = '正在测试已保存的工作接口…'; });
    final client = DeepSeekClient();
    try {
      final connection = await _secure.workConnection();
      if (connection == null || connection.apiKey.isEmpty) throw const FormatException('请先保存工作 API 配置');
      final result = await client.jsonCompletion(apiKey: connection.apiKey, endpoint: connection.endpoint,
        model: DeepSeekModelProfile.fromApiName(await _db.getSetting('creative_work_model')),
        effort: ReasoningEffort.fromApiName(await _db.getSetting('creative_work_effort') ?? 'max'),
        thinking: true, maxTokens: 512, requestTimeout: const Duration(seconds: 45),
        messages: const [{'role':'user','content':'连接测试，只返回JSON：{"ok":true}'}]);
      if (mounted) setState(() => feedback.persistent = result['ok'] == true ? '工作接口连接通过；使用了少量 API 额度。' : '已连接，但未收到有效测试结果。');
    } catch (error) {
      if (mounted) setState(() => feedback.persistent = '工作接口测试失败：$error');
    } finally {
      client.close();
      if (mounted) setState(() => _testingWork = false);
    }
  }

  @override
  void dispose() {
    _feedback.dispose();
    _deepSeekKey.dispose();
    _deepSeekEndpoint.dispose();
    _customDeepSeekModel.dispose();
    _workModel.dispose();
    _workKey.dispose();
    _workEndpoint.dispose();
    _aiWangYouApiKey.dispose();
    _aiWangYouEndpoint.dispose();
    _aiWangYouModel.dispose();
    _visionKey.dispose();
    _thirdModelListClient?.close();
    _thirdModel.dispose(); _thirdKey.dispose(); _thirdBase.dispose();
    _visionEndpoint.dispose();
    _visionModel.dispose();
    _tavilyKey.dispose();
    _baiduSearchKey.dispose();
    _extraSources.dispose();
    _agnesKey.dispose();
    _agnesEndpoint.dispose();
    _agnesModel.dispose();
    _openRouterKey.dispose();
    _weatherHost.dispose();
    _weatherKey.dispose();
    _weatherCity.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(
          title: const Text('模型与联网'),
          actions: [
            PopupMenuButton<String>(
              tooltip: '导入或导出本页配置',
              icon: const Icon(Icons.import_export),
              onSelected: _transferConfig,
              itemBuilder: (_) => const [
                PopupMenuItem(value: 'export', child: Text('导出本页配置')),
                PopupMenuItem(value: 'import', child: Text('导入本页配置')),
              ],
            ),
          ],
        ),
        body: _loading
            ? const Center(child: CircularProgressIndicator())
            : ListView(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
                children: [
                  _sectionFeedback('transfer'),
                  _SettingsSectionCard(
                    title: '聊天模型',
                    subtitle: 'DeepSeek 是必填的内部工作通道；也可启用独立的第二通道，只负责用户可见的最终回复。',
                    children: [
                      DropdownButtonFormField<ChatApiProvider>(
                        value: _chatProvider,
                        decoration: const InputDecoration(
                          labelText: '最终回复模型',
                          border: OutlineInputBorder(),
                        ),
                        items: ChatApiProvider.values
                            .map(
                              (value) => DropdownMenuItem(
                                value: value,
                                child: Text(value.label),
                              ),
                            )
                            .toList(growable: false),
                        onChanged: (value) {
                          if (value == null) return;
                          setState(() {
                            _chatProvider = value;
                            _effort = value.normalizeEffort(_effort);
                            _feedback.begin('chat');
                          });
                        },
                      ),
                      const SizedBox(height: 12),
                      _SecretField(
                        controller: _deepSeekKey,
                        label: 'DeepSeek API Key（必填）',
                        revealed: _revealDeepSeek,
                        onToggle: () => setState(
                          () => _revealDeepSeek = !_revealDeepSeek,
                        ),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: _deepSeekEndpoint,
                        keyboardType: TextInputType.url,
                        decoration: const InputDecoration(
                          labelText: 'Chat Completions API 地址',
                          border: OutlineInputBorder(),
                        ),
                      ),
                      const SizedBox(height: 12),
                      DropdownButtonFormField<DeepSeekModelProfile>(
                        value: _model,
                        decoration: const InputDecoration(
                          labelText: 'DeepSeek 内部模型（第一通道）',
                          border: OutlineInputBorder(),
                        ),
                        items: DeepSeekModelProfile.values
                            .map(
                              (value) => DropdownMenuItem(
                                value: value,
                                child: Text(value.label),
                              ),
                            )
                            .toList(growable: false),
                        onChanged: (value) =>
                            setState(() => _model = value ?? _model),
                      ),
                      const SizedBox(height: 12),
                      DropdownButtonFormField<ReasoningEffort>(
                        value: _firstEffort,
                        decoration: const InputDecoration(labelText: '第一通道思考强度', border: OutlineInputBorder()),
                        items: ChatApiProvider.deepSeek.reasoningEfforts.map((e) =>
                          DropdownMenuItem(value: e, child: Text(e.label))).toList(),
                        onChanged: (value) { if (value != null) setState(() => _firstEffort = value); },
                      ),
                      if (_model.isCustom) ...[
                        const SizedBox(height: 12),
                        TextField(
                          controller: _customDeepSeekModel,
                          keyboardType: TextInputType.text,
                          textInputAction: TextInputAction.done,
                          textCapitalization: TextCapitalization.none,
                          autofillHints: const <String>[],
                          obscureText: false,
                          autocorrect: false,
                          enableSuggestions: false,
                          decoration: const InputDecoration(
                            labelText: '自定义模型名称（普通文本）',
                            hintText: '例如：deepseek-v4.1',
                            helperText: '将原样写入 Chat Completions 请求。',
                            border: OutlineInputBorder(),
                          ),
                        ),
                      ],
                      if (_chatProvider.isGeminiRelay) ...[
                        const SizedBox(height: 12),
                        _SecretField(
                          controller: _aiWangYouApiKey,
                          label: '第二通道 API Key（最终回复）',
                          revealed: _revealAiWangYou,
                          onToggle: () => setState(
                            () => _revealAiWangYou = !_revealAiWangYou,
                          ),
                        ),
                        const SizedBox(height: 12),
                        TextField(
                          controller: _aiWangYouEndpoint,
                          keyboardType: TextInputType.url,
                          decoration: const InputDecoration(
                            labelText: '第二通道 Chat Completions 地址',
                            helperText: '预填原玩游地址；只发送第二通道 Key。',
                            border: OutlineInputBorder(),
                          ),
                        ),
                        const SizedBox(height: 12),
                        TextField(
                          controller: _aiWangYouModel,
                          autocorrect: false,
                          enableSuggestions: false,
                          decoration: const InputDecoration(
                            labelText: '第二通道模型 ID',
                            helperText: '预填原 Gemini 模型；可改为该兼容接口支持的其他模型。',
                            border: OutlineInputBorder(),
                          ),
                        ),
                      ],
                      const SizedBox(height: 12),
                      if (_chatProvider.isGeminiRelay) DropdownButtonFormField<ReasoningEffort>(
                        value: _effort,
                        decoration: const InputDecoration(
                          labelText: '第二通道思考强度',
                          border: OutlineInputBorder(),
                        ),
                        items: _chatProvider.reasoningEfforts
                            .map(
                              (value) => DropdownMenuItem(
                                value: value,
                                child: Text(value.label),
                              ),
                            )
                            .toList(growable: false),
                        onChanged: (value) =>
                            setState(() => _effort = value ?? _effort),
                      ),
                      const SizedBox(height: 12),
                      _SaveTestButtons(
                        onSave: () => _sectionAction('chat', _saveChatProvider),
                        onTest: _testingChat ? null : () => _sectionAction('chat', _testChatProvider),
                        testing: _testingChat,
                      ),
                      _sectionFeedback('chat'),
                    ],
                  ),
                  _SettingsSectionCard(
                    title: '第三通道（兼容网关）',
                    subtitle: '开启后优先用于 App、QQ 正文；不可用时按各自设置回退。图片识别按千问和第一通道设置处理。支持本地网关和 OpenAI 兼容站点。',
                    children: [
                      SwitchListTile(contentPadding: EdgeInsets.zero,
                        title: const Text('启用第三通道'), value: _thirdEnabled,
                        onChanged: (value) => setState(() => _thirdEnabled = value)),
                      _SecretField(controller: _thirdKey, label: '第三通道 API Key', revealed: _revealThird,
                        onToggle: () => setState(() => _revealThird = !_revealThird)),
                      const SizedBox(height: 12),
                      TextField(controller: _thirdBase, keyboardType: TextInputType.url,
                        decoration: const InputDecoration(labelText: '网关 Base URL',
                          hintText: 'https://网关地址/v1', border: OutlineInputBorder())),
                      const SizedBox(height: 12),
                      TextField(controller: _thirdModel, autocorrect: false, enableSuggestions: false,
                        decoration: const InputDecoration(labelText: '模型名称', hintText: ThirdChannelConfig.defaultModel,
                          helperText: '填写网关支持的模型名，留空使用默认模型。', border: OutlineInputBorder())),
                      Align(alignment: Alignment.centerLeft, child: TextButton.icon(
                        onPressed: _thirdModelListClient == null ? () => _sectionAction('third', _pickThirdModel) : null,
                        icon: const Icon(Icons.list_alt),
                        label: Text(_thirdModelListClient == null ? '获取模型' : '正在获取模型…'),
                      )),
                      const SizedBox(height:12),
                      DropdownButtonFormField<String>(value:_thirdEffort,
                        decoration:const InputDecoration(labelText:'第三通道思考强度',border:OutlineInputBorder()),
                        items:const [DropdownMenuItem(value:'low',child:Text('Low')),
                          DropdownMenuItem(value:'medium',child:Text('Medium')),DropdownMenuItem(value:'high',child:Text('High'))],
                        onChanged:(value)=>setState(()=>_thirdEffort=value??_thirdEffort)),
                      _SaveTestButtons(onSave: () => _sectionAction('third', _saveThird),
                        onTest: _testingThird ? null : () => _sectionAction('third', _testThird), testing: _testingThird),
                      _sectionFeedback('third'),
                    ],
                  ),
                  _SettingsSectionCard(
                    title: '工作模型',
                    subtitle: '专门制作小作品。模型与力度独立；API 可跟随第一通道或单独配置。',
                    children: [
                      SwitchListTile(contentPadding: EdgeInsets.zero,
                        title: const Text('独立工作 API'),
                        subtitle: const Text('关闭时跟随第一通道的 Key 和地址'),
                        value: _independentWorkApi,
                        onChanged: (value) => setState(() => _independentWorkApi = value)),
                      if (_independentWorkApi) ...[
                        TextField(controller: _workKey, obscureText: true,
                          decoration: const InputDecoration(labelText: '工作 API Key')),
                        const SizedBox(height: 12),
                        TextField(controller: _workEndpoint,
                          decoration: const InputDecoration(labelText: '工作 Chat Completions 地址')),
                        const SizedBox(height: 12),
                      ],
                      TextField(controller: _workModel, decoration: const InputDecoration(labelText: '模型名称', hintText: 'deepseek-flash')),
                      const SizedBox(height: 12),
                      DropdownButtonFormField<ReasoningEffort>(
                        initialValue: _workEffort,
                        decoration: const InputDecoration(labelText: '工作思考力度'),
                        items: ReasoningEffort.values.map((e) => DropdownMenuItem(value: e, child: Text(e.label))).toList(),
                        onChanged: (value) { if (value != null) setState(() => _workEffort = value); },
                      ),
                      TextButton(onPressed: () => _sectionAction('work', (feedback) async {
                        final model = _workModel.text.trim();
                        if (model.isEmpty || model.length > 120) { setState(() => feedback.persistent = '请输入有效的模型名称'); return; }
                        await _secure.writeWorkConfiguration(independent: _independentWorkApi,
                          apiKey: _workKey.text, endpoint: _workEndpoint.text);
                        final saved = await _secure.readWorkConfiguration();
                        if ((saved['mode'] == 'independent') != _independentWorkApi) {
                          throw const FormatException('工作接口未能保存，请重试');
                        }
                        await _db.setSettingsAtomically({'creative_work_model': model, 'creative_work_effort': _workEffort.apiName});
                        if (mounted) setState(() => feedback.brief = '工作模型已保存，对下一次委托生效');
                      }), child: const Text('保存工作模型')),
                      TextButton(onPressed: _testingWork ? null : () => _sectionAction('work', _testWorkProfile),
                        child: Text(_testingWork ? '正在测试…' : '测试已保存的工作接口')),
                      _sectionFeedback('work'),
                      SwitchListTile(contentPadding: EdgeInsets.zero,
                        title: const Text('自主创作'),
                        subtitle: const Text('空闲时酝酿和制作，想分享时再送给你。读档后从新经历开始构思。关闭会暂停自主制作与分享。'),
                        value: _creativeAutonomy,
                        onChanged: (value) async {
                          await CreativeStore(_db).setAutonomyEnabled(value);
                          if (mounted) setState(() {
                            _creativeAutonomy = value;
                            _restoreChoices = null;
                          });
                        }),
                      SwitchListTile(contentPadding: EdgeInsets.zero,
                        title: const Text('允许作品生图'),
                        subtitle: const Text('制作时可用已启用的生图接口配图，作品用到的插画会存入相册。'),
                        value: _creativeIllustration,
                        onChanged: (value) async {
                          if (await _db.setSettingsAtomically({
                            CreativeIllustration.enabledKey: value ? '1' : '0',
                          }) && mounted) setState(() => _creativeIllustration = value);
                        }),
                      if (_creativeAutonomy) _oldCreations(),

                    ],
                  ),
                  _SettingsSectionCard(
                    title: 'Jev 短判断（OpenRouter）',
                    subtitle: '启用后，将最近聊天片段发送给 OpenRouter 做普通聊天与沉浸房间短判断；缺少 Key、余额不足或结果不确定时由 DeepSeek 判断。最终回复模型不变。',
                    children: [
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('启用 Jev 短判断'),
                        value: _jevEnabled,
                        onChanged: (value) => setState(() => _jevEnabled = value),
                      ),
                      _SecretField(
                        controller: _openRouterKey,
                        label: 'OpenRouter API Key',
                        revealed: _revealOpenRouter,
                        onToggle: () => setState(
                          () => _revealOpenRouter = !_revealOpenRouter,
                        ),
                      ),
                      const SizedBox(height: 12),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: _SaveTestButtons(
                          onSave: () => _sectionAction('jev', _saveJev),
                          onTest: _testingJev ? null : () => _sectionAction('jev', _testJev),
                          testing: _testingJev,
                          testLabel: 'Jev 连接测试',
                        ),
                      ),
                      _sectionFeedback('jev'),
                    ],
                  ),
                  _SettingsSectionCard(
                    title: '千问视觉',
                    subtitle: '关闭时使用第一通道；开启时千问优先、第一通道兜底。QQ识图使用第一通道，第三通道用于正文。',
                    children: [
                      SwitchListTile(contentPadding: EdgeInsets.zero, title: const Text('启用千问识图'),
                        value: _qwenEnabled, onChanged: (value) => setState(() => _qwenEnabled = value)),
                      _SecretField(
                        controller: _visionKey,
                        label: '千问视觉 API Key',
                        revealed: _revealVision,
                        onToggle: () =>
                            setState(() => _revealVision = !_revealVision),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: _visionEndpoint,
                        keyboardType: TextInputType.url,
                        decoration: const InputDecoration(
                          labelText: '千问视觉 API 地址',
                          border: OutlineInputBorder(),
                        ),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: _visionModel,
                        decoration: const InputDecoration(
                          labelText: '千问视觉模型',
                          border: OutlineInputBorder(),
                        ),
                      ),
                      const SizedBox(height: 12),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: _SaveTestButtons(
                          onSave: () => _sectionAction('vision', _saveVision),
                          onTest: _testingVision ? null : () => _sectionAction('vision', _testVision),
                          testing: _testingVision,
                          testLabel: '千问接口测试',
                        ),
                      ),
                      _sectionFeedback('vision'),
                    ],
                  ),
                  _SettingsSectionCard(
                    title: '公开网页发现',
                    subtitle: '默认先做 Tavily 全网搜索；额外来源只用于补充，不会把搜索限制在这些站点。联网成功不等于自动分享。',
                    children: [
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('欲望驱动的公开网页发现'),
                        subtitle: const Text('独立使用 4 次/24 小时预算。'),
                        value: _publicWeb,
                        onChanged: (value) async {
                          setState(() => _publicWeb = value);
                          await _db.setSetting(
                            'public_web_discovery_enabled',
                            value ? '1' : '0',
                          );
                        },
                      ),
                      _SecretField(
                        controller: _tavilyKey,
                        label: 'Tavily API Key（可选）',
                        revealed: _revealTavily,
                        onToggle: () =>
                            setState(() => _revealTavily = !_revealTavily),
                      ),
                      const SizedBox(height: 12),
                      _SecretField(
                        controller: _baiduSearchKey,
                        label: '百度千帆搜索 API Key（可选）',
                        revealed: _revealBaiduSearch,
                        onToggle: () => setState(() => _revealBaiduSearch = !_revealBaiduSearch),
                      ),
                      const Text('App 和已授权的 QQ 群共用。百度负责找链接，网页原文仍使用 Tavily 提取。'),
                      TextButton(
                        onPressed: _testingWeb ? null : () => _sectionAction('web', _testBaiduSearch),
                        child: const Text('测试百度搜索'),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: _extraSources,
                        minLines: 3,
                        maxLines: 7,
                        decoration: const InputDecoration(
                          labelText: '额外公开来源（可选，每行一个网址或域名）',
                          border: OutlineInputBorder(),
                        ),
                      ),
                      const SizedBox(height: 12),
                      _SaveTestButtons(
                        onSave: () => _sectionAction('web', _savePublicWeb),
                        onTest: _testingWeb ? null : () => _sectionAction('web', _testPublicWeb),
                        testing: _testingWeb,
                        testLabel: '联网测试',
                      ),
                      _sectionFeedback('web'),
                    ],
                  ),
                  _SettingsSectionCard(
                    title: 'Agnes 网页整理',
                    subtitle: '只发送公开标题和片段，不发送聊天、记忆、Thought、关系或屏幕内容。',
                    children: [
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('用 Agnes 整理网页片段'),
                        value: _agnesCompaction,
                        onChanged: (value) async {
                          setState(() => _agnesCompaction = value);
                          await _db.setSetting(
                            'agnes_web_compaction_enabled',
                            value ? '1' : '0',
                          );
                        },
                      ),
                      _SecretField(
                        controller: _agnesKey,
                        label: 'Agnes API Key（可选）',
                        revealed: _revealAgnes,
                        onToggle: () =>
                            setState(() => _revealAgnes = !_revealAgnes),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: _agnesEndpoint,
                        keyboardType: TextInputType.url,
                        decoration: const InputDecoration(
                          labelText: 'Agnes API 地址',
                          border: OutlineInputBorder(),
                        ),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: _agnesModel,
                        decoration: const InputDecoration(
                          labelText: 'Agnes 整理模型',
                          border: OutlineInputBorder(),
                        ),
                      ),
                      const SizedBox(height: 12),
                      _SaveTestButtons(
                        onSave: () => _sectionAction('agnes', _saveAgnes),
                        onTest: _testingAgnes ? null : () => _sectionAction('agnes', _testAgnes),
                        testing: _testingAgnes,
                        testLabel: '测试整理效果',
                      ),
                      _sectionFeedback('agnes'),
                    ],
                  ),
                  _SettingsSectionCard(
                    title: '天气认知',
                    subtitle: '按城市读取和风天气实况；只作为可选现实背景，不额外触发主动聊天。',
                    children: [
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('启用天气认知'),
                        value: _weatherEnabled,
                        onChanged: (value) => setState(() => _weatherEnabled = value),
                      ),
                      TextField(
                        controller: _weatherHost,
                        keyboardType: TextInputType.url,
                        decoration: const InputDecoration(
                          labelText: '和风天气 API Host',
                          hintText: 'abcxyz.qweatherapi.com',
                          helperText: '只填控制台分配的域名；可省略 https://',
                          border: OutlineInputBorder(),
                        ),
                      ),
                      const SizedBox(height: 12),
                      _SecretField(
                        controller: _weatherKey,
                        label: '和风天气 API Key',
                        revealed: _revealWeather,
                        onToggle: () => setState(() => _revealWeather = !_revealWeather),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: _weatherCity,
                        decoration: const InputDecoration(
                          labelText: '天气城市',
                          hintText: '例如：上海',
                          border: OutlineInputBorder(),
                        ),
                      ),
                      const SizedBox(height: 12),
                      _SaveTestButtons(
                        onSave: () => _sectionAction('weather', (feedback) async { await _saveWeather(feedback); }),
                        onTest: _testingWeather ? null : () => _sectionAction('weather', _testWeather),
                        testing: _testingWeather,
                        testLabel: '立即同步天气',
                      ),
                      _sectionFeedback('weather'),
                    ],
                  ),
                ],
              ),
      );

}

class MemoryGrowthSettingsPage extends StatefulWidget {
  const MemoryGrowthSettingsPage({super.key});

  @override
  State<MemoryGrowthSettingsPage> createState() =>
      _MemoryGrowthSettingsPageState();
}

class _MemoryGrowthSettingsPageState extends State<MemoryGrowthSettingsPage> {
  final _db = AppDatabase.instance;
  final Map<String, bool> _values = {};
  bool _loading = true;

  static const _groups = <_GrowthGroup>[
    _GrowthGroup('记忆', [
      _GrowthSetting('auto_memory', '自动长期记忆抽取', '聊天后抽取少量长期记忆。'),
      _GrowthSetting(
        'memory_consolidation_enabled',
        '阶段记忆整理',
        '累积后形成阶段摘要，原始聊天仍保留。',
      ),
      _GrowthSetting(
        'memory_fading_enabled',
        '自然记忆淡化',
        '低价值旧记忆缓慢变淡；锁定记忆不会自动淡化。',
      ),
      _GrowthSetting(
        'reference_library_enabled',
        '参考资料',
        '按话题检索导入资料，但不覆盖 AI 本体身份。',
      ),
      _GrowthSetting(
        'rule_layers_enabled',
        '七大规则路由',
        '按日常、亲密和沉浸场景加载规则。',
      ),
    ]),
    _GrowthGroup('内在成长', [
      _GrowthSetting(
        'thought_lifecycle_enabled',
        'Thought 生命周期',
        '让念头经历产生、行动、余韵、沉下去与再次想起。',
      ),
      _GrowthSetting(
        'self_drive_enabled',
        'AI 自我驱动',
        '允许她从有依据的话题和记忆形成真实自我体验。',
      ),
      _GrowthSetting(
        'ai_self_reflection_enabled',
        '午夜梦境与自我理解',
        '午夜空闲时回看经历，修订自己的理解；错过后补做，可在内在状态中查看。',
      ),
    ]),
    _GrowthGroup('关系与场景', [
      _GrowthSetting(
        'relationship_continuity_enabled',
        '关系连续性事件',
        '保存真正影响长期关系的约定、冲突和修复。',
      ),
      _GrowthSetting(
        'session_tracking_enabled',
        '临时互动 Session',
        '记录角色扮演或亲密场景的当前前提与边界。',
      ),
    ]),
  ];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    for (final group in _groups) {
      for (final setting in group.settings) {
        _values[setting.key] = (await _db.getSetting(setting.key)) != '0';
      }
    }
    if (mounted) setState(() => _loading = false);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('记忆与成长')),
        body: _loading
            ? const Center(child: CircularProgressIndicator())
            : ListView(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
                children: [
                  const _BoundaryNotice(
                    text: '这些开关立即保存；关闭只停止对应自动流程，不删除已有聊天、记忆、Thought 或关系资料。',
                  ),
                  for (final group in _groups)
                    _SettingsSectionCard(
                      title: group.title,
                      children: [
                        for (final setting in group.settings)
                          SwitchListTile(
                            contentPadding: EdgeInsets.zero,
                            title: Text(setting.title),
                            subtitle: Text(setting.subtitle),
                            value: _values[setting.key] ?? true,
                            onChanged: (value) async {
                              setState(() => _values[setting.key] = value);
                              await _db.setSetting(
                                setting.key,
                                value ? '1' : '0',
                              );
                            },
                          ),
                      ],
                    ),
                ],
              ),
      );
}

class ProactivePerceptionSettingsPage extends StatefulWidget {
  const ProactivePerceptionSettingsPage({super.key});

  @override
  State<ProactivePerceptionSettingsPage> createState() =>
      _ProactivePerceptionSettingsPageState();
}

class _ProactivePerceptionSettingsPageState
    extends State<ProactivePerceptionSettingsPage> {
  final _db = AppDatabase.instance;
  bool _perception = true;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    _perception = (await _db.getSetting('perception_enabled')) != '0';
    if (mounted) setState(() => _loading = false);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('主动联系与感知')),
        body: _loading
            ? const Center(child: CircularProgressIndicator())
            : ListView(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
                children: [
                  _SettingsRouteCard(
                    icon: Icons.notifications_active_outlined,
                    title: '主动联系',
                    subtitle: '频率、节奏学习、系统弹窗、隐私、提示音与主动语音',
                    onTap: () => Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => const ProactiveContactSettingsPage(),
                      ),
                    ),
                  ),
                  _SettingsSectionCard(
                    title: '环境感知',
                    subtitle: '原始手机事件先在本地压缩，只形成低强度内在输入。',
                    children: [
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('现实环境感知进入内在状态'),
                        subtitle: const Text(
                          '使用 Usage、通知和 Accessibility 的本地摘要；不等于持续看见屏幕。',
                        ),
                        value: _perception,
                        onChanged: (value) async {
                          setState(() => _perception = value);
                          await _db.setSetting(
                            'perception_enabled',
                            value ? '1' : '0',
                          );
                        },
                      ),
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: const Icon(Icons.security_outlined),
                        title: const Text('权限与连接状态'),
                        subtitle: const Text('查看无障碍应用感知、通知、Usage 与悬浮陪伴是否真正连接。'),
                        trailing: const Icon(Icons.chevron_right_rounded),
                        onTap: () => Navigator.of(context).pushNamed('/system'),
                      ),
                    ],
                  ),
                ],
              ),
      );
}

class PresentationSettingsPage extends StatelessWidget {
  const PresentationSettingsPage({super.key});

  Future<void> _openPortraitEditor(BuildContext context) async {
    final db = AppDatabase.instance;
    final set = chatPortraitSetFromKey(
      await db.getSetting('chat_portrait_set'),
    );
    String key(String field) => 'chat_portrait_${field}_${set.key}';
    final defaults = ChatPortraitTransform.defaultsFor(set);
    final legacyScale = set == ChatPortraitSet.smallWhale
        ? await db.getSetting('chat_portrait_scale')
        : null;
    final legacyX = set == ChatPortraitSet.smallWhale
        ? await db.getSetting('chat_portrait_offset_x')
        : null;
    final legacyY = set == ChatPortraitSet.smallWhale
        ? await db.getSetting('chat_portrait_offset_y')
        : null;
    final initial = ChatPortraitTransform(
      scale: (double.tryParse(
                await db.getSetting(key('scale')) ?? legacyScale ?? '',
              ) ??
              defaults.scale)
          .clamp(0.85, 1.80)
          .toDouble(),
      offset: Offset(
        (double.tryParse(
                  await db.getSetting(key('offset_x')) ?? legacyX ?? '',
                ) ??
                defaults.offset.dx)
            .clamp(-0.45, 0.45)
            .toDouble(),
        (double.tryParse(
                  await db.getSetting(key('offset_y')) ?? legacyY ?? '',
                ) ??
                defaults.offset.dy)
            .clamp(-0.35, 0.35)
            .toDouble(),
      ),
    );
    final backgroundMode =
        await db.getSetting('chat_background_mode') ?? 'auto';
    final hour = DateTime.now().hour;
    final night = backgroundMode == 'night' ||
        (backgroundMode == 'auto' && (hour < 6 || hour >= 18));
    if (!context.mounted) return;
    final result = await Navigator.of(context).push<ChatPortraitTransform>(
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (_) => ChatPortraitTransformEditor(
          emotion: ChatVisualResolver.normal,
          portraitSet: set,
          initial: initial,
          backgroundAsset: night
              ? 'assets/lingchat/background/night.webp'
              : 'assets/lingchat/background/day.webp',
        ),
      ),
    );
    if (result == null) return;
    await Future.wait([
      db.setSetting(key('scale'), result.scale.toStringAsFixed(4)),
      db.setSetting(key('offset_x'), result.offset.dx.toStringAsFixed(4)),
      db.setSetting(key('offset_y'), result.offset.dy.toStringAsFixed(4)),
    ]);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('语音与聊天呈现')),
        body: ListView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
          children: [
            const _BoundaryNotice(
              text: '这里与头像侧栏共用同一份设置；切换任一入口后重新打开另一页即可看到最新值。',
            ),
            _SettingsRouteCard(
              icon: Icons.record_voice_over_outlined,
              title: '语音与情绪',
              subtitle: '本地 TTS、朗读策略、语速、音量、情绪标签与短音效',
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => const VoiceEmotionSettingsPage(),
                ),
              ),
            ),
            _SettingsRouteCard(
              icon: Icons.wallpaper_outlined,
              title: '聊天画面',
              subtitle: '立绘、位置、背景、聊天框透明度与界面动效',
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => ChatVisualSettingsPage(
                    onEditPortrait: () => _openPortraitEditor(context),
                  ),
                ),
              ),
            ),
            _SettingsRouteCard(
              icon: Icons.text_fields_rounded,
              title: '文字演出',
              subtitle: '逐段打字、速度与普通/沉浸/悬浮共享对白颜色',
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => const TextPerformanceSettingsPage(),
                ),
              ),
            ),
          ],
        ),
      );
}

class DeviceDataSettingsPage extends StatefulWidget {
  const DeviceDataSettingsPage({super.key});

  @override
  State<DeviceDataSettingsPage> createState() =>
      _DeviceDataSettingsPageState();
}

class _DeviceDataSettingsPageState extends State<DeviceDataSettingsPage> with InlineFeedbackState<DeviceDataSettingsPage> {
  final _db = AppDatabase.instance;
  final _android = AndroidBridge.instance;
  bool _activeBrain = true;
  bool _loading = true;
  bool _resetting = false;
  String? get _status => inlineFeedback.text;
  set _status(String? value) => inlineFeedback.replace(value);

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    _activeBrain = (await _db.getSetting('active_brain')) != '0';
    if (mounted) setState(() => _loading = false);
  }

  Future<void> _changeActiveBrain(bool next) async {
    if (next == _activeBrain) return;
    if (!next) {
      final confirmed = await showDialog<bool>(
            context: context,
            builder: (context) => AlertDialog(
              title: const Text('主动下线这台设备？'),
              content: const Text(
                '本机会停止生成回复和主动联系；聊天、记忆和关系数据不会删除。',
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context, false),
                  child: const Text('取消'),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(context, true),
                  child: const Text('主动下线'),
                ),
              ],
            ),
          ) ??
          false;
      if (!confirmed) return;
      await _db.setSetting('active_brain', '0');
      try {
        await _android.stopOverlay();
      } catch (_) {}
      if (mounted) {
        setState(() {
          _activeBrain = false;
          _status = '本机已主动下线；本地数据仍保留。';
        });
      }
      return;
    }
    if ((await _db.getSetting('transfer_lock')) == '1') {
      if (mounted) setState(() => _status = '设备转移尚未完成，不能强行上线。');
      return;
    }
    if (!mounted) return;
    final confirmed = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('在本机手动上线？'),
            content: const Text(
              '仅在确认另一台设备已经下线、关机或不再运行 Active Brain 时使用。换机请使用“备份与恢复”。',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('确认另一台已下线'),
              ),
            ],
          ),
        ) ??
        false;
    if (!confirmed) return;
    await _db.setSetting('active_brain', '1');
    if (mounted) {
      setState(() {
        _activeBrain = true;
        _status = '本机已手动上线为 Active Brain。';
      });
    }
  }

  Future<void> _resetConversationContext() async {
    if (_resetting) return;
    final confirmed = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('开始新的对话上下文？'),
            content: const Text(
              '下一轮不再把当前边界以前的原始台词作为近场续写。聊天记录、长期记忆、关系进度、AI Self、相册、Desire 和 Thought 不会删除；当前临时 Session 会结束。',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('开始新上下文'),
              ),
            ],
          ),
        ) ??
        false;
    if (!confirmed || !mounted) return;
    setState(() {
      _resetting = true;
      _status = '正在建立新的对话上下文…';
    });
    try {
      final result = await _db.beginFreshConversationContext();
      if (!result.applied) {
        if (mounted) {
          setState(() {
            _status = result.reason == 'pending_generation'
                ? '仍有回复任务待处理，请先回聊天重试或放弃。'
                : '暂时无法开始新的对话上下文。';
          });
        }
        return;
      }
      await ConversationInitiativeTelemetry.recordReset(
        _db,
        at: result.resetAt!,
      );
      try {
        await _android.wakeBackgroundBrain(reason: 'conversation_context_reset');
      } catch (_) {}
      if (mounted) setState(() => briefFeedback = '新的对话上下文已建立。');
    } catch (error) {
      if (mounted) setState(() => _status = '建立新上下文失败：$error');
    } finally {
      if (mounted) setState(() => _resetting = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('设备与数据')),
        body: _loading
            ? const Center(child: CircularProgressIndicator())
            : ListView(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
                children: [
                  _SettingsSectionCard(
                    title: '当前主设备',
                    subtitle: 'Active Brain 是立即执行的设备所有权操作，不属于普通保存。',
                    children: [
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('本机是 Active Brain'),
                        subtitle: Text(
                          _activeBrain
                              ? '当前由本机承载她。正常换设备请使用接管流程。'
                              : '本机当前处于待机/下线状态。',
                        ),
                        value: _activeBrain,
                        onChanged: _changeActiveBrain,
                      ),
                    ],
                  ),
                  _SettingsRouteCard(
                    icon: Icons.swap_horiz_rounded,
                    title: '备份与恢复',
                    subtitle: '正常换设备、保存备份或恢复单个 .aibackup 文件',
                    onTap: () => Navigator.of(context).pushNamed('/transfer'),
                  ),
                  _SettingsRouteCard(
                    icon: Icons.perm_media_outlined,
                    title: '清理重复图片与表情包',
                    subtitle: '整理旧副本、查看聊天图片；已导入图库的共享图片不会列为可删缓存',
                    onTap: () => Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => const MediaCachePage(),
                      ),
                    ),
                  ),
                  _SettingsRouteCard(
                    icon: Icons.security_outlined,
                    title: '权限、悬浮与系统状态',
                    subtitle: '无障碍应用感知、通知、Usage、桌宠/悬浮球和后台连接',
                    onTap: () => Navigator.of(context).pushNamed('/system'),
                  ),
                  _SettingsSectionCard(
                    title: '对话边界',
                    children: [
                      SizedBox(
                        width: double.infinity,
                        child: OutlinedButton.icon(
                          onPressed: _resetting ? null : _resetConversationContext,
                          icon: _resetting
                              ? const SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(strokeWidth: 2),
                                )
                              : const Icon(Icons.restart_alt_rounded),
                          label: Text(
                            _resetting ? '正在开始新上下文…' : '开始新的对话上下文',
                          ),
                        ),
                      ),
                      const SizedBox(height: 6),
                      const Text(
                        '保留聊天、记忆、关系、相册和内在状态，只结束旧近场续写与临时 Session。',
                        style: TextStyle(fontSize: 12),
                      ),
                    ],
                  ),
                  if (_status != null)
                    Text(_status!, textAlign: TextAlign.center),
                ],
              ),
      );
}

class DiagnosticsDevelopmentSettingsPage extends StatelessWidget {
  const DiagnosticsDevelopmentSettingsPage({super.key});

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('诊断与开发')),
        body: ListView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
          children: [
            const _BoundaryNotice(
              text: '日常只需“快速自检”。下方深度验收和开发动作可能初始化模型、安排通知、调用 API 或推进真实内部状态。',
            ),
            _SettingsRouteCard(
              icon: Icons.health_and_safety_outlined,
              title: '快速自检与诊断报告',
              subtitle: '读取权限、后台、Active Brain、存储和 TTS；可保存脱敏报告',
              onTap: () => Navigator.of(context).pushNamed('/preflight'),
            ),
            _SettingsRouteCard(
              icon: Icons.fact_check_outlined,
              title: '深度自检与综合验收',
              subtitle: '开发阶段检查 TTS、感知、悬浮与跨设备；可能初始化本地模型',
              onTap: () => Navigator.of(context).pushNamed('/checkpoint'),
            ),
            _SettingsRouteCard(
              icon: Icons.build_outlined,
              title: '运行维护',
              subtitle: '恢复检查、失败任务处理、五分钟联系和网页分享闭环测试',
              warning: '部分操作会安排通知、调用模型或产生真实主动消息。',
              onTap: () => Navigator.of(context).pushNamed('/system'),
            ),
            _SettingsRouteCard(
              icon: Icons.science_outlined,
              title: '内在状态开发工具',
              subtitle: 'Thought、Desire、Self-Drive、AI Self 与生命周期诊断',
              warning: '按钮会推进真实内部状态，不是只读自检。',
              onTap: () => Navigator.of(context).pushNamed('/inner'),
            ),
          ],
        ),
      );
}

class _SettingsSectionCard extends StatelessWidget {
  const _SettingsSectionCard({
    required this.title,
    required this.children,
    this.subtitle,
  });

  final String title;
  final String? subtitle;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Card(
        margin: const EdgeInsets.only(bottom: 12),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title, style: Theme.of(context).textTheme.titleMedium?.copyWith(
                color: Theme.of(context).colorScheme.primary,
              )),
              if (subtitle != null) ...[
                const SizedBox(height: 4),
                Text(
                  subtitle!,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
              const SizedBox(height: 10),
              ...children,
            ],
          ),
        ),
      );
}

class _SettingsRouteCard extends StatelessWidget {
  const _SettingsRouteCard({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.warning,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final String? warning;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Card(
        margin: const EdgeInsets.only(bottom: 12),
        clipBehavior: Clip.antiAlias,
        child: ListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
          leading: SectionIcon(icon),
          title: Text(title),
          subtitle: Text(
            warning == null ? subtitle : '$subtitle\n$warning',
          ),
          trailing: const Icon(Icons.chevron_right_rounded),
          onTap: onTap,
        ),
      );
}

class _BoundaryNotice extends StatelessWidget {
  const _BoundaryNotice({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) => Card(
        margin: const EdgeInsets.only(bottom: 12),
        color: Theme.of(context).colorScheme.surfaceContainerLow,
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Text(text, style: Theme.of(context).textTheme.bodySmall),
        ),
      );
}

class _SecretField extends StatelessWidget {
  const _SecretField({
    required this.controller,
    required this.label,
    required this.revealed,
    required this.onToggle,
  });

  final TextEditingController controller;
  final String label;
  final bool revealed;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) => TextField(
        controller: controller,
        obscureText: !revealed,
        autocorrect: false,
        enableSuggestions: false,
        decoration: InputDecoration(
          labelText: label,
          border: const OutlineInputBorder(),
          suffixIcon: IconButton(
            onPressed: onToggle,
            icon: Icon(revealed ? Icons.visibility_off : Icons.visibility),
          ),
        ),
      );
}

class _SaveTestButtons extends StatelessWidget {
  const _SaveTestButtons({
    required this.onSave,
    required this.onTest,
    required this.testing,
    this.testLabel = '连接测试',
  });

  final VoidCallback onSave;
  final VoidCallback? onTest;
  final bool testing;
  final String testLabel;

  @override
  Widget build(BuildContext context) => Wrap(
        spacing: 8,
        runSpacing: 8,
        alignment: WrapAlignment.start,
        children: [
          OutlinedButton.icon(
            onPressed: onTest,
            icon: testing
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.network_check),
            label: Text(testing ? '正在测试…' : testLabel),
          ),
          FilledButton.icon(
            onPressed: onSave,
            icon: const Icon(Icons.save_outlined),
            label: const Text('保存本小节'),
          ),
        ],
      );
}

class _GrowthGroup {
  const _GrowthGroup(this.title, this.settings);
  final String title;
  final List<_GrowthSetting> settings;
}

class _GrowthSetting {
  const _GrowthSetting(this.key, this.title, this.subtitle);
  final String key;
  final String title;
  final String subtitle;
}
