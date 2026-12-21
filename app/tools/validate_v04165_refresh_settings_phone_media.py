#!/usr/bin/env python3
"""Static contracts for +209 refresh, error, rules, media and phone fixes."""

from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]


def read(relative: str) -> str:
    return (ROOT / relative).read_text(encoding="utf-8")


def require(text: str, *tokens: str) -> None:
    missing = [token for token in tokens if token not in text]
    assert not missing, f"missing contract tokens: {missing}"


def require_ordered(text: str, *tokens: str) -> None:
    start = 0
    for token in tokens:
        position = text.find(token, start)
        assert position != -1, f"missing or out-of-order token: {token}"
        start = position + len(token)


def method(text: str, declaration: str) -> str:
    start = text.index(declaration)
    return text[start:text.index("\n  }\n", start)]


def main() -> None:
    assert any(
        version in read("pubspec.yaml")
        for version in ("version: 0.41.65+209", "version: 0.41.66+210", "version: 0.41.67+211")
    )
    assert any(
        label in read("lib/core/agent/agent_self_reader.dart")
        for label in (
            "static const buildLabel = 'v0.41.65+209';",
            "static const buildLabel = 'v0.41.66+210';",
            "static const buildLabel = 'v0.41.67+211';",
        )
    )

    app = read("lib/app.dart")
    chat_page = read("lib/features/chat/chat_page.dart")
    more = read("lib/features/more/companion_more_page.dart")
    require(app, "void _openMore()", "onOpenMore: _openMore")
    require(
        chat_page,
        "subtitle: '浏览全部功能分类。'",
        "widget.onOpenMore?.call();",
        "回复已截断，仍确认保留？",
        "保留这段回复",
        "_confirmRegenerateLatestReply",
    )
    assert "pushNamed('/settings')" not in chat_page
    require(more, "按功能查找陪伴、关系、能力、手机感知与数据设置。")
    assert any(
        label in more
        for label in (
            "AI Companion · v0.41.65+209",
            "AI Companion · v0.41.66+210",
            "AI Companion · v0.41.67+211",
        )
    )
    assert "先按稳定职责分开入口" not in more
    assert "这次不换皮肤" not in more

    database = read("lib/core/database/app_database.dart")
    chat_controller = read("lib/features/chat/chat_controller.dart")
    immersive_repo = read("lib/core/immersive/immersive_room_repository.dart")
    immersive_controller = read("lib/core/immersive/immersive_room_controller.dart")
    # R10.5: a confirmed restart retires the current answer before streaming.
    # Stopping it must leave the question editable outside the conversation.
    restart = method(database, "Future<GenerationJob?> restartLatestCompletedReply(")
    require_ordered(restart, "transaction<bool>", "latest.first['id'] != assistantMessageId",
                    "oldSource.revision != expectedRevision", "await _retireReplacedReply(",
                    "'completed_at': null", "user_regenerated_completed_reply",
                    "oldSource.revision + 1", "return true;")
    retire = method(database, "Future<void> _retireReplacedReply(")
    require(retire, "message_ref_count - 1", "DerivedSourceStore.revoke(",
            "sourceWillBeDeleted(txn, assistantMessageId)", "[assistantMessageId, 'assistant']")
    assert "album_ref_count" not in retire
    stop = method(database, "Future<bool> cancelGenerationJobByUser(")
    require_ordered(stop, "cancelled_by_user", "'interrupted_turn_displays'",
                    "'user_content'", "sourceWillBeDeleted(txn, userMessageId)",
                    "[userMessageId, 'user']")
    assert "_restorePreviousAnswer(" not in database
    assert "keepPreviousAnswerForDraft(" not in chat_controller
    chat_retry = method(chat_controller, "Future<void> regenerateLatestReply(")
    require_ordered(chat_retry, "await db.restartLatestCompletedReply(",
                    "expectedRevision: assistant.sourceRevision", "messages = await db.recentMessages(",
                    "_safeNotify()", "await _runTrustedCurrentProcessGeneration(")

    require(immersive_controller, "regenerateLatestReply", "latestAssistantMessageId",
            "await repository.interruptUserMessageForDisplay(", "expectedSourceUser: user")
    retry = method(immersive_controller, "Future<void> regenerateIncompleteReply(")
    require_ordered(retry, "await repository.removeLatestAssistantForRegeneration(",
                    "art.forget(assistantId)", "_replacingAssistantId = null",
                    "await _streamFinalRequest(")
    require(immersive_repo, "saved['replaces'] != replacingAssistantId",
            "await _canReplace(txn, roomId, source, replacingAssistantId)",
            "rows.first['id'] != assistantId", "summarized_message_count <",
            "_sameSource(rows.last, source)")
    remove = immersive_repo.split(" removeLatestAssistantForRegeneration(", 1)[1].split(
        "}, workFence: workFence);", 1)[0]
    require_ordered(remove, "draft['replaces'] != assistantId",
                    "await _requireReplySource(txn, roomId, sourceUser, assistantId)",
                    "await _removeAssistant(txn, roomId, assistantId)")
    require_ordered(immersive_repo, "Future<void> _removeAssistant(", "await _removeArt(",
                    "await txn.delete('immersive_messages'", "if (removed != 1)")
    # Replies and legacy +615 drafts still validate their original source.
    checked = immersive_repo.index("await _requireReplySource(txn, roomId, sourceUser, replacingAssistantId)")
    commit = immersive_repo[checked:immersive_repo.index("}, workFence: workFence);", checked)]
    require_ordered(commit, "await _requireReplySource(", "await _removeAssistant(",
                    "await txn.insert('immersive_messages'",
                    "cancellation?.throwIfCancelled()")

    presentation = read("lib/core/presentation/generation_presentation_policy.dart")
    overlay_dart = read("lib/core/platform/background_chat_command_server.dart")
    overlay_kotlin = read(
        "android/app/src/main/kotlin/com/aicompanion/localfirst/OverlayBubbleService.kt"
    )
    require(presentation, "isErrorNotice", "text.contains('Gemini')")
    require(overlay_dart, "'notice_is_error':", "'notice': controller.notice ?? ''")
    require(overlay_kotlin, "noticeIsError", "Color.rgb(255, 135, 145)")

    rules = read("lib/core/rules/rule_layer_content_v04155_user_defaults.dart")
    defaults = read("lib/core/rules/rule_layer_defaults.dart")
    prompt = read("lib/core/immersive/immersive_prompt_builder.dart")
    require(
        rules,
        "非性交姿势（例如手交、口交、乳交）不会同步高潮",
        "除非女性AI在非性交的同时在自慰",
        "[【色情描写强化模块】（世界级专业水准 · 零容错执行）",
    )
    assert "重要：色情模块，一定要认真执行" not in rules
    require(defaults, "legacyEditableRuleLayerSha256V04165IntimacyCleanup")
    require(
        prompt,
        "正文中的叙述、动作与神态直接书写",
        "禁止用全角或半角圆括号包裹",
    )

    storage = read("lib/core/storage/media_blob_storage.dart")
    attachment_storage = read("lib/core/storage/message_attachment_storage.dart")
    require(
        storage,
        "final originalSha = await contentSha256(original);",
        "id: originalSha",
        "if (await target.exists())",
        "内容寻址媒体发生哈希冲突",
    )
    require(
        attachment_storage,
        "final blob = await blobStorage.store(",
        "final canonical = await blobStorage.db.mediaBlobById(blob.id);",
        "if (canonical == null) throw StateError('media_blob_registration_failed');",
        "blobId: canonical.id",
    )

    phone = read("lib/core/phone/simulated_phone_repository.dart")
    policy = read("lib/core/phone/simulated_phone_policy.dart")
    notes = read("lib/core/phone/simulated_note_generator.dart")
    require(
        phone,
        "Random.secure().nextInt",
        "latestDailyContinuity(limit: 30)",
        "random_daily_continuity:",
        "DeepSeekSimulatedNoteGenerator",
    )
    assert "noteText(" not in phone + policy
    require(notes, "自由挑一个真实细节或心绪", "不是新的记忆、人格结论或学习证据")
    require(
        policy,
        "thought.strength >= 0.48",
        "value >= 0.34",
        "value >= baseline - 0.03",
    )

    runner = read("lib/core/ai/durable_generation_runner.dart")
    assert runner.count("if (selectedSticker != null) selectedSticker.attachment") == 1

    print("v0.41.65 refresh, settings, phone, media and immersive contracts passed")


if __name__ == "__main__":
    main()
