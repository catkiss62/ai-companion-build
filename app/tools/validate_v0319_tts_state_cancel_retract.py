#!/usr/bin/env python3
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[1]


def read(path: str) -> str:
    return (ROOT / path).read_text(encoding="utf-8")


pubspec = read("pubspec.yaml").replace("version: 0.42.78+322", "version: 0.42.77+321").replace("version: 0.42.77+321", "version: 0.42.76+320").replace("version: 0.42.76+320", "version: 0.42.75+319").replace("version: 0.42.75+319", "version: 0.42.74+318").replace("version: 0.42.74+318", "version: 0.42.73+317").replace("version: 0.42.73+317", "version: 0.42.72+316").replace("version: 0.42.72+316", "version: 0.42.71+315").replace("version: 0.42.71+315", "version: 0.42.70+314").replace("version: 0.42.70+314", "version: 0.42.69+313").replace("version: 0.42.69+313", "version: 0.42.68+312")
match = re.search(r"^version:\s*(\d+)\.(\d+)\.(\d+)\+(\d+)\s*$", pubspec, re.M)
assert match, "missing app version"
assert tuple(map(int, match.groups())) >= (0, 31, 9, 51)

database = read("lib/core/database/app_database.dart")
schema = re.search(r"static const int schemaVersion = (\d+);", database)
assert schema and int(schema.group(1)) >= 20
cancel_start = database.index("Future<bool> cancelGenerationJobByUser")
cancel_end = database.index("Future<bool> isGenerationRunCurrent", cancel_start)
cancel = database[cancel_start:cancel_end]
for token in [
    "db.transaction<bool>",
    "status IN ('pending','running','retry_wait')",
    "'status': 'cancelled_by_user'",
    "where: 'id = ? AND role = ?'",
    "whereArgs: [userMessageId, 'user']",
]:
    assert token in cancel, token

queue = read("lib/core/tts/tts_playback_queue.dart")
for token in [
    "enum TtsPlaybackPhase { idle, synthesizing, playing }",
    "final TtsPlaybackPhase phase",
    "final String? ownerId",
    "ownerId: session.ownerId",
]:
    assert token in queue, token
assert "session.playbackActive" in queue

controller = read("lib/features/chat/chat_controller.dart")
for token in [
    "ownerId: result.assistant!.id",
    "ownerId: message.id",
    "activeGenerationTtsPhase",
    "messages = await db.recentMessages(limit: 120)",
]:
    assert token in controller, token
if any(version in pubspec for version in (
    "version: 0.41.55+196", "version: 0.41.55+197", "version: 0.41.55+198",
    "version: 0.41.55+199",
    "version: 0.41.56+200",
    "version: 0.41.57+201",
    "version: 0.41.58+202",
    "version: 0.41.59+203",
)):
    # Fixed-segment Genie playback starts only from the committed assistant
    # message; there is intentionally no provisional provider-stream owner.
    assert "ttsPlayback.playText(" in controller
    assert "ttsPlayback.beginStream(" not in controller
else:
    assert "ownerId: job.assistantMessageId" in controller

page = read("lib/features/chat/chat_page.dart")
assert "SpeechActionButton(" in page
button = read("lib/core/tts/speech_action_button.dart")
for token in [
    "Icons.volume_up_outlined",
    "TtsPlaybackPhase.synthesizing",
    "TtsPlaybackPhase.playing",
    "'…'",
    "'■'",
]:
    assert token in button, token
assert "Icons.stop_circle_outlined" not in button
assert "onPressed: onPressed" in button
assert "停止生成语音" in button

server = read("lib/core/platform/background_chat_command_server.dart")
assert "case 'ttsSnapshot':" in server
assert "state?.phase.name" in server
assert "state?.ownerId" in server

overlay = read("android/app/src/main/kotlin/com/aicompanion/localfirst/OverlayBubbleService.kt")
for token in [
    '"ttsSnapshot"',
    'TTS_POLL_MS = 160L',
    'R.drawable.ic_volume_up_outlined',
    '"synthesizing" ->',
    'text = if (phase == "synthesizing") "…" else "■"',
    'setOnClickListener { speakMessage(messageId) }',
]:
    assert token in overlay, token
assert 'smallButton("停语音")' not in overlay
speech_action = overlay[overlay.index("private fun speechAction("):overlay.index("private fun proactiveIntentLabel")]
assert 'phase == "synthesizing" || phase == "playing"' in speech_action
assert 'setOnClickListener { stopSpeech(messageId, lease, request) }' in speech_action
assert 'val lease = overlayTtsLease' in speech_action
assert 'val request = preparingSpeech' in speech_action
assert 'PlaybackSessionRegistry.observeSpeech(playbackChanged)' in overlay
assert 'PlaybackSessionRegistry.removeSpeechObserver(playbackChanged)' in overlay
assert 'stopOverlaySpeech(lease, messageId)' in overlay
poll = overlay[overlay.index("private fun pollTtsState("):overlay.index("private fun scheduleTtsPoll(")]
assert poll.index('if (syncNativeSpeech()) return') < poll.index('invokeOverlayRead(')
assert (ROOT / "android/app/src/main/res/drawable/ic_volume_up_outlined.xml").is_file()

tests = read("test/tts_playback_queue_test.dart")
assert "reports synthesizing, playing, and idle" in tests
assert "auto streaming announces synthesis" in tests

print("v0.31.9 TTS state and cancelled-turn withdrawal validation passed")
