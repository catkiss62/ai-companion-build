import '../database/app_database.dart';
import '../database/brain_work_fence.dart';
import '../diagnostics/third_channel_diagnostics.dart';
import '../storage/secure_config.dart';
import 'deepseek_client.dart';
import 'final_reply_failure_policy.dart';
import 'final_reply_route.dart';
import 'model_profile.dart';

/// Visible replies to a completed background task share the App's normal final
/// channels. Each caller owns its task, admission and transactional receipt.
Future<({String text, String model})> writeAppDelivery({
  required AppDatabase db,
  required DeepSeekClient client,
  required DeepSeekModelProfile model,
  required List<Map<String, Object?>> messages,
  required Future<bool> Function() current,
  required String lane,
  required String executionId,
  Future<void> Function()? onAttempt,
  Future<void> Function(String reason)? onSecondaryFailure,
}) async {
  final config = SecureConfig.instance;
  final provider = await config.readChatProvider();

  final route = FinalReplyRoute(
    secondChannelEnabled: provider.isGeminiRelay,
    onThirdDiagnostic: (await ThirdChannelDiagnostics.capture(
      db,
      lane: lane,
    ))?.record,
  );
  String text = '';
  String modelName = model.apiName;
  Future<String> request(bool second) async {
    if (!await current()) throw const BrainWorkInvalidated();
    final apiKey =
        (second
                ? await config.readFinalReplyApiKey()
                : await config.readApiKey())
            ?.trim() ??
        '';
    if (apiKey.isEmpty) throw const FormatException('missing_api_key');
    await onAttempt?.call();
    final buffer = StringBuffer();
    var done = false;
    var finish = '';
    modelName = second ? await config.readFinalReplyModel() : model.apiName;
    await for (final delta in client.streamChat(
      apiKey: apiKey,
      endpoint: second
          ? await config.readFinalReplyEndpoint()
          : await config.readEndpoint(),
      requestProvider: second ? provider : null,
      modelName: second ? modelName : null,
      // Delivery is visible dialogue, with provider-default output
      // limits like ordinary chat; the body-size safeguard stays below.
      model: model,
      effort: ReasoningEffort.high,
      thinking: second,
      finalReplyRoute: route,
      thirdChannelSecure: config,
      thirdChannelCurrent: current,
      requestTimeout: const Duration(seconds: 60),
      messages: messages,
      usageLane: second ? '${lane}_final' : lane,
      usageExecutionId: executionId,
    )) {
      buffer.write(delta.content);
      if (buffer.length > 6000) {
        throw const FormatException('completion_too_long');
      }
      if (delta.done || delta.finishReason != null) done = true;
      if (delta.finishReason != null) finish = delta.finishReason!;
    }
    if (route.thirdChannelIncomplete) {
      throw GenerationStreamIncompleteException(
        content: buffer.toString(),
        finishReason: finish,
      );
    }
    final body = buffer.toString().trim();
    final failure = FinalReplyFailurePolicy.incompleteResponseFailure(
      sawTerminalSignal: done,
      finishReason: finish,
      content: body,
    );
    if (failure != null) throw failure;
    if (body.isEmpty || body == 'WAIT') throw const EmptyFinalReplyException();
    return body;
  }

  if (route.useSecondChannel) {
    try {
      text = await request(true);
    } on BrainWorkInvalidated {
      rethrow;
    } catch (error) {
      if (!await current()) throw const BrainWorkInvalidated();
      if (route.thirdChannelIncomplete) rethrow;
      route.recordFailure(error);
      await onSecondaryFailure?.call(
        FinalReplyFailurePolicy.userCategory(error),
      );
    }
  }
  if (text.isEmpty) text = await request(false);
  if (route.usedThirdChannel) {
    modelName = route.thirdModelName;
  } else if (route.firstModelName != null) {
    modelName = route.firstModelName!;
  }
  return (text: text, model: modelName);
}
