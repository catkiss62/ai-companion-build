#!/usr/bin/env python3
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[1]


def read(path: str) -> str:
    return (ROOT / path).read_text(encoding="utf-8")


pubspec = read("pubspec.yaml").replace("version: 0.42.78+322", "version: 0.42.77+321").replace("version: 0.42.77+321", "version: 0.42.76+320").replace("version: 0.42.76+320", "version: 0.42.75+319").replace("version: 0.42.75+319", "version: 0.42.74+318").replace("version: 0.42.74+318", "version: 0.42.73+317").replace("version: 0.42.73+317", "version: 0.42.72+316").replace("version: 0.42.72+316", "version: 0.42.71+315").replace("version: 0.42.71+315", "version: 0.42.70+314").replace("version: 0.42.70+314", "version: 0.42.69+313").replace("version: 0.42.69+313", "version: 0.42.68+312")
match = re.search(r"^version:\s*(\d+)\.(\d+)\.(\d+)\+(\d+)\s*$", pubspec, re.M)
assert match, "missing app version"
assert tuple(map(int, match.groups())) >= (0, 31, 8, 50)

database = read("lib/core/database/app_database.dart")
schema = re.search(r"static const int schemaVersion = (\d+);", database)
assert schema and int(schema.group(1)) >= 20

server = read("lib/core/platform/background_chat_command_server.dart")
for token in [
    "overlay_generation_snapshot.dart",
    "case 'generationSnapshot':",
    "case 'cancelGeneration':",
    "await controller.cancelCurrentGeneration(targetJobId: targetJob)",
    "_overlaySendEpoch",
    "streamingReasoning",
    "streamingContent",
]:
    assert token in server, token

snapshot = read("lib/core/platform/overlay_generation_snapshot.dart")
for token in [
    "class OverlayGenerationSnapshot",
    "'cancelling'",
    "'thinking'",
    "'answering'",
    "'idle'",
    "'reasoning': reasoning",
    "'content': content",
]:
    assert token in snapshot, token

overlay = read(
    "android/app/src/main/kotlin/com/aicompanion/localfirst/OverlayBubbleService.kt"
)
for token in [
    'if (chatSending) cancelGenerationFromOverlay() else sendFromOverlay()',
    'private fun cancelGenerationFromOverlay()',
    '"cancelGeneration"',
    '"generationSnapshot"',
    'beginGenerationPolling()',
    'GENERATION_POLL_MS = 140L',
    'STREAMING_MESSAGE_ID = "overlay:streaming"',
    'map["reasoning"] as? String',
    'map["content"] as? String',
    'private fun stopSpeech(messageId: String, lease: Long?, request: String?)',
    'stopOverlaySpeech(lease, messageId)',
]:
    assert token in overlay, token
assert any(token in overlay for token in (
    'if (live) "🧠 思考中" else "🧠 思考"',
    'if (reasoningExpanded) "▾  THINKING" else "▸  THINKING"',
))

# The nearby stop action must stay generation-aware instead of disabling the
# only reachable button. Speech controls may evolve independently.
send_start = overlay.index("private fun sendFromOverlay()")
send_end = overlay.index("private fun cancelGenerationFromOverlay()", send_start)
send_block = overlay[send_start:send_end]
assert "chatSend?.isEnabled = false" not in send_block
assert "setComposerGenerationState(sending = true)" in send_block

test = read("test/overlay_generation_snapshot_test.dart")
assert "without inventing text" in test
assert "正在比较两种回答方式" in test

print("v0.31.8 overlay stop and live stream validation passed")
