#!/usr/bin/env python3
"""Wiring gate paired with native Android and HTTP behavior tests."""
from pathlib import Path

app = Path(__file__).resolve().parents[1]
read = lambda p: (app / p).read_text()
host = read("android/app/src/main/java/com/catkiss/senlive2dcompanion/CaicaiCompanionView.java")
assert "extends GLSurfaceView" in host
assert "readyAfterDraw" in host and "releaseComplete.await" in host
assert "16_666_667L" in host
assert not (app / "android/app/src/main/java/com/catkiss/senlive2dcompanion/CaicaiTextureSurface.java").exists()
repo = read("android/app/src/main/kotlin/com/catkiss/senlive2dcompanion/CaicaiModelRepository.kt")
assert 'Live2DProfiles.directory(profile)).canonicalFile' in repo
profiles = read("android/app/src/main/kotlin/com/catkiss/senlive2dcompanion/Live2DProfiles.kt")
assert 'if (profile == CAICAI) "caicai-live2d" else "deepseek-live2d"' in profiles
assert "CaicaiModelPaths.relative(staging, maid)" in repo
assert "CaicaiModelPaths.relative(current, maid)" in repo
assert "relativeTo(staging)" not in repo
stage = read("lib/widgets/caicai_live2d_stage.dart")
assert "_watchLoading" in stage and "画面加载未完成" in stage
assert "exists ? '已导入模型'" not in stage
for p in ["ai/durable_generation_runner.dart", "mcp/cedar_toy_autonomy_engine.dart",
          "phone/calendar_reminder_followup.dart"]:
    source = read("lib/core/" + p)
    assert "FinalReplyRoute(" in source and "finalRoute.useSecondChannel" in source, p
    assert "finalRoute.recordFailure(" in source, p
# Room authors are explicitly selected. The ordinary fallback contract
# above would let other providers silently replace a selected writer.
room = read("lib/core/immersive/immersive_room_controller.dart")
assert "source == ImmersiveModelSource.third" in room and "client.tryThirdChannel(" in room
assert "requestProvider: selected.provider" in room and "modelName: selected.model" in room
assert "finalReplyRoute:" not in room and "second_channel_failure" not in room
proactive = read("lib/core/desire/proactive_engine.dart")
# +347: proactive routing now lives in a candidate-only helper. Verify the
# actual delegation and its bounded retry rather than requiring obsolete
# inline route mutations. HTTP/cancellation/lease behavior is tested in Dart.
for token in ["FinalReplyRoute(secondChannelEnabled: finalProvider.isGeminiRelay,",
              "ProactiveFinalReplyRetry.generate<_ProactiveGenerationCandidate>",
              "route: finalRoute", "secondChannelConfigured: finalApiKey.isNotEmpty",
              "canContinue: proactiveRequestAllowed",
              "request: ({required bool secondChannel}) => request(gemini: secondChannel)",
              "validateSecondChannel: (result)",
              "FinalReplyFailurePolicy.incompleteResponseFailure(",
              "if (result.content.isEmpty) throw const EmptyFinalReplyException()"]:
    assert token in proactive, token
retry = read("lib/core/desire/proactive_final_reply_retry.dart")
policy = read("lib/core/ai/final_reply_failure_policy.dart")
assert "static const int maxGeminiAttempts = 2;" in policy
for token in ["if (route.useSecondChannel)", "if (!secondChannelConfigured)",
              "missing_gemini_final_reply_key",
              "attempt <= FinalReplyFailurePolicy.maxGeminiAttempts",
              "validateSecondChannel(candidate)",
              "if (candidate == null) return null",
              "on GenerationSuspendedByRuntimeGateException {\n            rethrow;",
              "on GenerationCancelledByUserException {\n            rethrow;",
              "route.recordFailure(failures.last)"]:
    assert token in retry, token
assert "FinalReplyFailurePolicy.isTransient" not in retry
assert retry.count("request(secondChannel: true)") == 1
assert retry.count("request(secondChannel: false)") == 1
success = retry.index("if (accepted)")
failure = retry.index("route.recordFailure(failures.last)")
fallback = retry.index("request(secondChannel: false)")
assert retry.index("request(secondChannel: true)") < success < failure < fallback
assert "return ProactiveReplyResult(" in retry[success:failure]
assert "if (!await canContinue()) return null;" in retry[failure:fallback]
assert retry.count("if (!await canContinue()) return null;") >= 3
assert "commitProactiveMessageIfCurrent" not in retry
assert (app / "test/proactive_final_reply_retry_test.dart").is_file()
assert "geminiAttempted" not in proactive and "geminiSucceeded" not in proactive
assert proactive.count("await generateCandidate(retryContext)") == 2
assert "generated = await generateFinal(correctionMessages)" in read("lib/core/ai/durable_generation_runner.dart")
runner = read("lib/core/ai/durable_generation_runner.dart")
assert "if (!finalProvider.isGeminiRelay && streamedToolPreamble.isNotEmpty && turnGoals.isEmpty &&" in runner
assert "preambleSource?.provider == replySource?.provider" in runner
assert "preambleSource?.model == replySource?.model" in runner
# Valley reads can be revoked while the reply is streaming. Restored
# checkpoints must withhold these as well as planning and island prose.
# See r2991_valley_read_guard_test.dart for the interrupted turn.
assert "bool hasPrivateRead() => hasValleyRead() || hasPhoneRead();" in runner
assert "final privateRead = hasPrivateRead();" in runner
assert "if (!inTransaction && phone != null && !await phone(null)) return false;" in runner
assert "if (phone != null && !await phone(txn)) throw const GenerationSourceChangedException();" in runner
assert "if (!privateRead && emitDeltas)" in runner
checkpoint = " ".join(runner.split())
# A scoped selection can see a private directory before a view exists.
# Withhold its live deltas, interrupted checkpoint and completed planning text.
assert "if (!privateRead && !emitDeltas && publishReasoning && delta.reasoning.isNotEmpty)" in checkpoint
assert ("partialReasoning: privateRead || !publishReasoning && !emitDeltas "
        "? '' : visibleTranscript.snapshot(") in checkpoint
assert "emitDeltas: false, publishReasoning: !privateSelection," in checkpoint
assert ("if (!privateSelection && result.reasoning.isNotEmpty) { "
        "visibleTranscript.addPlanning(result.reasoning);") in checkpoint
selection = runner.partition(" scopedPlan(")[2].partition("return result.toolCalls;")[0]
assert "generateInternal(messages,tools:definitions,privateSelection:true)" in "".join(selection.split()).replace(",)", ")")
assert ("partialContent: privateRead || usageLane == 'agent_tool_planning' || "
        "expressingIsland ? '' : EmotionEnvelope.streamingVisible(content)") in checkpoint
assert "FinalReplyRoute.prepareMessages(messages)" in read("lib/core/ai/deepseek_client.dart")
pet = read("android/app/src/main/kotlin/com/aicompanion/localfirst/pet/PetExperimentalCalibration.kt")
for token in ["scale: Float = 1.51f", "widthScale: Float = 0.91f", "yDp: Float = 1f",
              "gamma: Float = 0.86f", "whitePoint: Int = 230", "saturation: Float = 1f"]:
    assert token in pet, token
print("Caicai native host, canonical import, visible final-reply routes and screenshot defaults wired")
