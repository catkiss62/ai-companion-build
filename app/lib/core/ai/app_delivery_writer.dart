import '../database/app_database.dart';
import '../database/brain_work_fence.dart';
import '../diagnostics/third_channel_diagnostics.dart';
import '../storage/secure_config.dart';
import 'chat_api_provider.dart';
import 'deepseek_client.dart';
import 'final_reply_failure_policy.dart';
import 'final_reply_route.dart';
import 'model_profile.dart';
import 'third_channel_event.dart';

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
  final replyProfile = await config.readReplyProfile();
  final provider = replyProfile.provider;

  final diagnostics = await ThirdChannelDiagnostics.capture(db, lane: lane);
  ThirdChannelEvent? thirdResponse;
  final route = FinalReplyRoute(
    secondChannelEnabled: provider.isGeminiRelay,
    onThirdDiagnostic: (event) {
      // An HTTP success can still be a rejected completion. Emit one record
      // for this request, after the delivery-specific body check.
      if (event.outcome == 'success') {
        thirdResponse = event;
      } else {
        diagnostics?.record(event);
      }
    },
  );
  String modelName = model.apiName;
  Future<String> request(bool second) async {
    if (!await current()) throw const BrainWorkInvalidated();
    // onAttempt may yield while the user saves a different route. Keep the
    // host, credential and model from the same snapshot throughout this call.
    final profile = second || !provider.isGeminiRelay
        ? (apiKey: replyProfile.apiKey, endpoint: replyProfile.endpoint)
        : await config.readFirstProfile();
    if (profile.apiKey.isEmpty) throw const FormatException('missing_api_key');
    await onAttempt?.call();
    final buffer = StringBuffer();
    var done = false;
    var finish = '';
    modelName = second ? replyProfile.model : model.apiName;
    await for (final delta in client.streamChat(
      apiKey: profile.apiKey,
      endpoint: profile.endpoint,
      requestProvider: second ? provider : ChatApiProvider.deepSeek,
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

  // streamChat first attempts the optional third channel and only then
  // falls through to the requested channel. A rejected third-channel body
  // must advance past that author, not mark the untouched relay as failed.
  late final String text;
  while (true) {
    final second = route.useSecondChannel;
    String? rejectedBody;
    try {
      text = await request(second);
      break;
    } on BrainWorkInvalidated {
      rethrow;
    } catch (error) {
      if (!await current()) throw const BrainWorkInvalidated();
      if (route.thirdChannelIncomplete) rethrow;
      if (route.usedThirdChannel) {
        final code = switch (error) {
          EmptyFinalReplyException() => 'empty',
          GenerationStreamIncompleteException(reason: GenerationIncompleteReason.incompleteStructure)
              => 'structured_incomplete',
          FormatException(message: 'completion_too_long') => 'response_too_large',
          _ => null,
        };
        if (code == null) rethrow; // Never replay an interrupted body.
        route.recordThirdFailure(error, code: code);
        rejectedBody = code;
        continue;
      }
      if (!second) rethrow;
      route.recordFailure(error);
      await onSecondaryFailure?.call(FinalReplyFailurePolicy.userCategory(error));
    } finally {
      final event = thirdResponse;
      thirdResponse = null;
      if (event != null) diagnostics?.record(event, rejectedBody: rejectedBody);
    }
  }
  if (route.usedThirdChannel) {
    modelName = route.thirdModelName;
  } else if (route.firstModelName != null) {
    modelName = route.firstModelName!;
  }
  return (text: text, model: modelName);
}
