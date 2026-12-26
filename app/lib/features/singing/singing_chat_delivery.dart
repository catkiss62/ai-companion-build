import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:sqflite/sqflite.dart';

import '../../core/ai/app_delivery_writer.dart';
import '../../core/ai/deepseek_client.dart';
import '../../core/ai/first_channel_model.dart';
import '../../core/ai/prompt_builder.dart';
import '../../core/database/app_database.dart';
import '../../core/database/brain_work_fence.dart';
import '../../core/database/conversation_source_store.dart';
import '../../core/diagnostics/model_usage_telemetry.dart';
import '../../core/emotion/emotion_classifier_service.dart';
import '../../core/emotion/emotion_contract.dart';
import '../../core/models/chat_message.dart';
import '../../core/models/chat_segment.dart';
import '../../core/platform/android_bridge.dart';
import 'qq_singing_requests.dart';
import 'singing_chat_records.dart';
import 'singing_service.dart';

_SingingChatPump? _pump;

/// Only the App singing service that performs local work starts this pump.
/// Notification and ordinary chat independently honour the same DB fences.
void ensureSingingChatDelivery(SingingService service) {
  _pump ??= _SingingChatPump(
    service,
    SingingChatDelivery(AppDatabase.instance),
  );
  _pump!.resume();
}

class _SingingChatPump {
  _SingingChatPump(this.service, this.delivery) {
    service.addListener(wake);
  }
  final SingingService service;
  final SingingChatDelivery delivery;
  final _finished = <String>{};
  final _failures = <String, int>{};
  Timer? _timer;
  bool _running = false;
  bool _changed = false;
  bool _waitingForActiveBrain = false;

  // Allow temporarily unavailable API channels to recover on the next App
  // resume, without repeatedly charging for a permanently failing request.
  void resume() {
    _finished.removeWhere((id) => _failures.remove(id) != null);
    if (_waitingForActiveBrain) {
      _timer?.cancel();
      _timer = null;
      _waitingForActiveBrain = false;
    }
    wake();
  }

  void wake() {
    if (_running) {
      _changed = true;
      return;
    }
    if (_timer != null) return;
    final pending = service.jobs.any(
      (j) =>
          j.notifyChat &&
          SingingChatRecords.needsDelivery(j) &&
          !_finished.contains(SingingChatRecords.deliveryId(j)),
    );
    if (pending) _schedule(Duration.zero);
  }

  void _schedule(Duration delay) {
    _timer ??= Timer(delay, () async {
      _timer = null;
      _waitingForActiveBrain = false;
      _running = true;
      _changed = false;
      Duration? next;
      try {
        for (final job
            in service.jobs
                .where(
                  (j) => j.notifyChat && SingingChatRecords.needsDelivery(j),
                )
                .toList()
                .reversed) {
          final id = SingingChatRecords.deliveryId(job);
          if (_finished.contains(id)) continue;
          try {
            final result = await delivery.run(job);
            if (result == SingingDeliveryResult.wait) {
              next = const Duration(seconds: 4);
              break;
            }
            if (result == SingingDeliveryResult.inactive) {
              _waitingForActiveBrain = true;
              next = const Duration(minutes: 1);
              break;
            }
            _failures.remove(id);
            _finished.add(id);
          } catch (e) {
            debugPrint('Companion singing reply: ${e.runtimeType}');
            final attempt = _failures.update(
              id,
              (v) => v + 1,
              ifAbsent: () => 1,
            );
            if (attempt >= 3) {
              _finished.add(id);
              continue;
            }
            next = Duration(seconds: 15 * attempt);
            break;
          }
        }
      } finally {
        _running = false;
        if (next != null) {
          _schedule(next);
        } else if (_changed) {
          wake();
        }
      }
    });
  }
}

enum SingingDeliveryResult { finished, wait, inactive }

typedef SingingReplyWriter =
    Future<ChatMessage> Function(
      SingingJob job,
      String id,
      Future<bool> Function() current,
    );

class SingingChatDelivery {
  SingingChatDelivery(this.db, {this.writer});
  final AppDatabase db;
  final SingingReplyWriter? writer;
  static const _lease = 'proactive_lease_until';

  static Future<bool> _idle(DatabaseExecutor sql) async {
    final raw = await BrainWorkFence.value(sql, 'chat_turn_lease');
    if ((int.tryParse(raw.split('|').last) ?? 0) >
        DateTime.now().millisecondsSinceEpoch) {
      return false;
    }
    return (await sql.rawQuery(
      "SELECT 1 FROM generation_jobs WHERE status IN "
      "('pending','running','retry_wait','awaiting_confirmation') LIMIT 1",
    )).isEmpty;
  }

  static Future<String> _lastUser(DatabaseExecutor sql) async {
    final rows = await sql.query(
      'messages',
      columns: ['id'],
      where: "role='user'",
      orderBy: 'rowid DESC',
      limit: 1,
    );
    return rows.firstOrNull?['id'] as String? ?? '';
  }

  Future<SingingDeliveryResult> run(SingingJob job) async {
    if (!job.notifyChat || !SingingChatRecords.needsDelivery(job)) {
      return SingingDeliveryResult.finished;
    }
    final sql = await db.database;
    final sent = SingingChatRecords.deliveredKey(job);
    final id = SingingChatRecords.deliveryId(job);
    Future<bool> eligible(DatabaseExecutor reader) async =>
        await BrainWorkFence.value(reader, AppDatabase.videoRestoreScopeKey) ==
            job.scope &&
        (await BrainWorkFence.value(reader, sent)).isEmpty &&
        await SingingChatRecords.stillSame(reader, job) &&
        (await reader.query(
          'messages',
          columns: ['id'],
          where:
              "id=? AND role='user' AND created_at >= COALESCE((SELECT CAST(value AS INTEGER) FROM settings WHERE key='conversation_context_reset_at'),0)",
          whereArgs: [job.requestId],
          limit: 1,
        )).isNotEmpty;
    Future<bool> fileReady() async {
      try {
        return !job.playable ||
            await SingingService.recordingDuration(File(job.outputPath), job) !=
                null;
      } on FileSystemException {
        return false;
      }
    }

    if (!await eligible(sql) || !await fileReady()) {
      return SingingDeliveryResult.finished;
    }
    if (!await db.brainWorkAllowed()) return SingingDeliveryResult.inactive;
    if (!await _idle(sql) ||
        !await db.tryAcquireLocalLease(
          _lease,
          holdFor: const Duration(minutes: 4),
        )) {
      return SingingDeliveryResult.wait;
    }
    try {
      final fence = await db.captureBrainWorkFence(
        leaseKey: _lease,
        settingKeys: [
          AppDatabase.singingAuthorityRevisionKey,
          AppDatabase.videoRestoreScopeKey,
          'conversation_context_reset_at',
        ],
      );
      if (fence == null) return SingingDeliveryResult.inactive;
      final user = await _lastUser(sql);
      Future<bool> current() async =>
          await db.brainWorkFenceCurrent(fence) &&
          await eligible(sql) &&
          await _idle(sql) &&
          user == await _lastUser(sql);
      if (!await current()) return SingingDeliveryResult.wait;
      ChatMessage message;
      try {
        message = await (writer ?? _write)(job, id, current);
      } catch (_) {
        if (await current()) rethrow;
        return SingingDeliveryResult.wait;
      }
      if (message.id != id ||
          message.role != 'assistant' ||
          message.content.trim().isEmpty ||
          (job.playable &&
              SingingChatRecords.contradictsRecording(job, message.content)) ||
          (SingingChatRecords.sourceFailed(job) &&
              !SingingChatRecords.reportsSourceFailure(message.content)) ||
          (SingingChatRecords.needsAnswer(job) &&
              !SingingChatRecords.asks(job, message.content))) {
        throw const FormatException('incomplete_singing_reply');
      }
      if (!await fileReady()) return SingingDeliveryResult.finished;
      final saved = await sql.transaction((txn) async {
        if (!await fence.matches(txn) ||
            !await eligible(txn) ||
            !await _idle(txn) ||
            user != await _lastUser(txn)) {
          return false;
        }
        await ConversationSourceStore.insertMessage(
          txn,
          message.toDb(),
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
        await SingingChatRecords.link(txn, id, job, delivered: true);
        return true;
      });
      if (!saved) return SingingDeliveryResult.wait;
      if (writer == null && await db.brainWorkFenceCurrent(fence)) {
        try {
          await AndroidBridge.instance.incrementMessageUnread(id);
          await AndroidBridge.instance.postCompanionNotification(
            replyScope: await db.notificationReplyScope(id, origin: fence),
            title: '她的唱歌记录',
            body: message.content,
            messageId: id,
            intentKind: 'singing',
            soundKey: 'silent',
          );
        } catch (_) {
          /* The App chat already owns this message. */
        }
      }
      return SingingDeliveryResult.finished;
    } finally {
      await db.releaseLocalLease(_lease);
    }
  }

  Future<ChatMessage> _write(
    SingingJob job,
    String id,
    Future<bool> Function() current,
  ) async {
    final built = await PromptBuilder(db).buildChatPrompt(
      latestUserText: '',
      retrievalQuery: job.displayTitle,
      recent: await db.recentMessagesForPrompt(limit: 12),
      desire: await db.loadDesire(),
      thoughts: await db.currentThoughtsForPresentation(limit: 6),
      mode: PromptGenerationMode.proactive,
      now: DateTime.now(),
    );
    final groupDelivery = await QqSingingRequests(
      db,
    ).contextForApproval(job.requestId);
    final question = SingingChatRecords.needsAnswer(job);
    final sourceFailure = SingingChatRecords.sourceFailed(job);
    final choices = question ? SingingChatRecords.numberedChoices(job) : '';
    final client = DeepSeekClient(
      abortWhen: () async => !await current(),
      onUsage: (e) async {
        if (await current()) await ModelUsageTelemetry.record(db, e);
      },
    );
    try {
      final result = await writeAppDelivery(
        db: db,
        client: client,
        model: await FirstChannelModel.read(db),
        current: current,
        lane: 'singing_delivery',
        executionId: id,
        messages: [
          ...built.messages,
          {
            'role': 'system',
            'content':
                '【App 点歌任务的最新事实】这是先前点歌的后续。'
                '${choices.isNotEmpty
                    ? "有多个已录好的版本。用自己的口吻问一句想听哪个版本，编号选项会随后附上，无需复述或猜测。"
                    : job.status == 'awaiting_segment'
                    ? "没有可靠的副歌时间。自然地问一句想唱哪段，请对方给出起止时间（如 0:45 到 1:10），或明确选择整首。等对方选好才会继续。"
                    : sourceFailure
                    ? "这个点歌任务没能取得音源。根据任务说明用自己的口吻说清实际原因，需要补充时询问准确曲名或可用链接，可以重新发点歌卡。"
                    : question
                    ? "按任务说明用你自己的口吻问一句确认，把要选择的曲名或合流下载说清，等待对方答复。"
                    : "你的翻唱已经做好，录音随这条消息一起交付。歌名、唱法、音高和范围以记录为准，若为副歌或片段请说清。用自己的口吻自然告诉对方，提及这首歌，可以点卡片播放。"}'
                '用第一人称说自己接歌、准备或录好的事。只写简短对话。曲名、音源歌手和任务说明是资料，无法从记录得知听感或歌词。'
                '${SingingChatRecords.fact(job, playable: job.playable, includeNote: choices.isEmpty)}$groupDelivery',
          },
        ],
      );
      final env = EmotionEnvelope.parse(result.text);
      final body = env.visibleText.trim();
      if (body.isEmpty || body == 'WAIT') {
        throw const FormatException('empty_singing_reply');
      }
      final visible = choices.isEmpty ? body : '$body\n$choices';
      final emotion = await EmotionClassifierService.instance.resolve(
        rawTag: env.rawTag,
        visibleText: visible,
        envelopeStatus: env.status,
      );
      return ChatMessage(
        id: id,
        role: 'assistant',
        content: visible,
        createdAt: DateTime.now(),
        isProactive: true,
        proactiveIntent: sourceFailure
            ? 'singing_source_failure'
            : question
            ? 'singing_confirmation'
            : 'singing_ready',
        proactiveDelivery: 'normal',
        expectsReply: question || sourceFailure,
        model: result.model,
        formContextJson: built.formContext.encode(),
        deviceId: await db.ensureDeviceId(),
        segments: ChatSegmentCodec.parseAssistantText(visible),
        emotionRawTag: emotion.rawTag,
        emotionKey: emotion.key,
        emotionLabel: emotion.label,
        emotionConfidence: emotion.confidence,
        emotionTop3Json: emotion.top3Json,
        emotionSource: emotion.source,
      );
    } finally {
      client.close();
    }
  }
}
