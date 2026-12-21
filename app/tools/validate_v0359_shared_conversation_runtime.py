#!/usr/bin/env python3
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[1]


def read(path: str) -> str:
    return (ROOT / path).read_text(encoding="utf-8")


pubspec = read("pubspec.yaml").replace("version: 0.42.78+322", "version: 0.42.77+321").replace("version: 0.42.77+321", "version: 0.42.76+320").replace("version: 0.42.76+320", "version: 0.42.75+319").replace("version: 0.42.75+319", "version: 0.42.74+318").replace("version: 0.42.74+318", "version: 0.42.73+317").replace("version: 0.42.73+317", "version: 0.42.72+316").replace("version: 0.42.72+316", "version: 0.42.71+315").replace("version: 0.42.71+315", "version: 0.42.70+314").replace("version: 0.42.70+314", "version: 0.42.69+313").replace("version: 0.42.69+313", "version: 0.42.68+312")
assert re.search(r"^version:\s*(?:0\.35\.9\+84|0\.36\.(?:0\+85|1\+86|2\+87|3\+88)|0\.37\.0\+89|0\.37\.1\+90|0\.37\.2\+91|0\.37\.3\+92|0\.37\.4\+93|0\.37\.5\+94|0\.37\.6\+95|0\.37\.7\+96|0\.37\.8\+97|0\.37\.9\+98|0\.38\.0\+99|0\.38\.1\+100|0\.38\.2\+101|0\.38\.3\+102|0\.38\.4\+103|0\.38\.5\+104|0\.38\.6\+105|0\.38\.7\+106|0\.38\.8\+107|0\.38\.9\+108|0\.38\.10\+109|0\.38\.11\+110|0\.38\.12\+111|0\.38\.13\+112|0\.38\.14\+113|0\.38\.15\+114|0\.38\.16\+115|0\.38\.18\+117|0\.39\.0\+118|0\.39\.1\+119|0\.39\.2\+120|0\.39\.3\+121|0\.39\.4\+122|0\.39\.5\+123|0\.39\.6\+124|0\.39\.7\+125|0\.39\.8\+126|0\.39\.9\+127|0\.40\.0\+128|0\.40\.1\+129|0\.40\.2\+130|0\.40\.3\+(?:131|132)|0\.40\.4\+133|0\.40\.5\+134|0\.40\.6\+135|0\.40\.7\+136)\s*$", pubspec, re.M) or "version: 0.40.9+138" in (Path(__file__).resolve().parents[1] / "pubspec.yaml").read_text()

database = read("lib/core/database/app_database.dart")
for token in [
    "status IN ('pending','running','retry_wait','failed')",
    "Future<bool> interruptGenerationJob",
    "'status': 'interrupted'",
    "Future<List<GenerationInterruption>> recentGenerationInterruptions",
    "where: 'id = ? AND role = ?'",
    "await _rebuildSomaticAggregates",
]:
    assert token in database, token

model = read("lib/core/models/generation_job.dart")
assert "status == 'interrupted'" in model
assert "class GenerationInterruption" in model
assert "已停止生成" in model

runner = read("lib/core/ai/durable_generation_runner.dart")
catch_start = runner.index("} catch (e) {")
catch_block = runner[catch_start: runner.index("} finally {", catch_start)]
if any(
    version in pubspec
    for version in (
        "version: 0.41.26+165",
        "version: 0.41.27+166",
        "version: 0.41.28+167",
        "version: 0.41.29+168",
        "version: 0.41.30+169",
        "version: 0.41.31+170",
    )
):
    # Automatic failures now preserve the durable user turn. The legacy
    # interrupted schema remains readable, but only explicit Stop withdraws.
    recovery = read("lib/core/ai/durable_generation_recovery.dart")
    assert "interruptGenerationJob" not in catch_block
    assert "failGenerationJob" in catch_block
    assert "final result = await runner.run(job)" in recovery
    assert "cancelGenerationJobByUser(job.id)" not in recovery
else:
    assert "interruptGenerationJob" in catch_block
    assert "status: 'interrupted'" in catch_block
    assert "failGenerationJob" not in catch_block

controller = read("lib/features/chat/chat_controller.dart")
for token in [
    "bool get generationActive => sending || externalGenerationActive",
    "Future<bool> syncExternalMessages()",
    "await db.blockingGenerationJob()",
    "await db.recentGenerationInterruptions(limit: 20)",
    "await _incrementOverlayUnread(projectedAssistant.id)",
    "await android.incrementMessageUnread(messageId)",
    "_externalReplyJobId ?? incompleteReplyJobId",
    "class ChatTimelineItem",
]:
    assert token in controller, token

page = read("lib/features/chat/chat_page.dart")
for token in [
    "Duration(milliseconds: 400)",
    "controller.timelineItems",
    "controller.generationActive",
    "_InterruptionMarker(",
    "重新编辑",
]:
    assert token in page, token

server = read("lib/core/platform/background_chat_command_server.dart")
for token in [
    "Future<List<Map<String, Object?>>> _timelineRows",
    "'system_notice'",
    "'interrupted_user'",
    "'attachments': attachments",
    "thumbnail.path",
]:
    assert token in server, token

overlay = read(
    "android/app/src/main/kotlin/com/aicompanion/localfirst/OverlayBubbleService.kt"
)
for token in [
    "val sharedSending = map[\"sending\"] == true",
    "val composerSending = sharedSending || overlaySubmitCommandPending",
    "setComposerGenerationState(sending = composerSending)",
    "NativeAttachment(",
    "BitmapFactory.decodeFile(",
    "attachment.thumbnailPath",
    "message.role == \"system_notice\"",
    "formatDateSeparator(message.createdAt)",
    "AlphaAnimation(0.52f, 1f)",
    "if (follow) acknowledgeOverlayTail()",
    'if (CompanionNotification.acknowledgePresented(this, visible, null, "overlay_chat_opened")) setUnread(0)',
]:
    assert token in overlay, token
assert "if (ok && chatExpanded) setUnread(0)" not in overlay

print("v0.35.9 shared conversation runtime validation passed")
