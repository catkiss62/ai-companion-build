import 'playback_intent.dart';
import 'dart:typed_data';

import '../database/app_database.dart';
import '../models/chat_language_variant.dart';
import '../personality/playful_form_state.dart';
import 'native_tts_provider.dart';
import 'tts_playback_queue.dart';
import 'tts_playback_tuning.dart';
import 'tts_provider.dart';
import 'tts_queue_service.dart';
import 'tts_text_processor.dart';
import 'tts_voice_profile.dart';

class TtsService implements TtsQueueService, TtsSessionFactory, TtsPlaybackLeaseOwner, TtsPresentationQueueService {
  TtsService({
    AppDatabase? db,
    TtsProvider? provider,
    TtsTextProcessor? processor,
    this.qFormOverride,
  })  : db = db ?? AppDatabase.instance,
        provider = provider ?? NativeTtsProvider.instance,
        processor = processor ?? const TtsTextProcessor();

  final AppDatabase db;
  final TtsProvider provider;
  final TtsTextProcessor processor;
  final Future<bool> Function()? qFormOverride;
  bool? _appliedAutoAffinity;
  // A service is shared by several queues, and a fresh service can be opened
  // for manual preview. Diagnostics belong to the latest playback request.
  static final _latestClaim = Expando<Object>();
  Object? _claim;
  bool _failed = false;

  Future<bool> isSilentOrVibrate() async {
    final native = provider;
    if (native is! NativeTtsProvider) return false;
    try {
      return await native.isSilentOrVibrate();
    } catch (_) {
      // Older bridges still have a mandatory check at beginAudioStream.
      return false;
    }
  }
  @override
  int? get playbackLease => provider is NativeTtsProvider ? (provider as NativeTtsProvider).playbackLease : null;
  @override
  Future<TtsQueueService> openPlaybackSession({bool? qForm, String? ownerId}) async {
    final claim = Object();
    _latestClaim[db] = claim;
    TtsProvider? owned;
    try {
      owned = provider is NativeTtsProvider ? await (provider as NativeTtsProvider).claimPlayback(ownerId: ownerId) : provider;
      final frozen = qForm ?? (qFormOverride != null ? await qFormOverride!() : (await PlayfulFormStore(db).load()).qForm);
      return TtsService(db: db, provider: owned, processor: processor, qFormOverride: () async => frozen)
        .._claim = claim;
    } catch (error) {
      await _recordError(error.toString(), claim: claim);
      if (owned is NativeTtsProvider || identical(_latestClaim[db], claim)) {
        await owned?.stop();
      }
      rethrow;
    }
  }


  /// Read-only settings and quick preflight must not bind the ONNX process.
  Future<TtsStatus> localStatus() => provider is NativeTtsProvider
      ? (provider as NativeTtsProvider).localStatus()
      : provider.status();

  @override
  Future<TtsVoiceMode> resolveVoice(TtsEmotionCue? emotion) async {
    final configured = TtsVoiceMode.fromSetting(
      await db.getSetting('tts_voice_mode'),
    );
    final resolved = TtsVoiceProfilePolicy.resolve(
      configured,
      emotionKey: emotion?.key ?? '',
      confidence: emotion?.confidence ?? 0,
    );
    if (!identical(_claim, _latestClaim[db])) return resolved;
    try {
      await db.setSetting(
        'last_tts_resolved_voice',
        '${configured.key}|${resolved.key}|${emotion?.key ?? ''}|${(emotion?.confidence ?? 0).toStringAsFixed(2)}',
      );
    } catch (_) {
      // Diagnostics are best-effort and must never block optional speech.
    }
    return resolved;
  }

  Future<void> _ensureRuntimeProfile() async {
    final enabled = (await db.getSetting('tts_auto_affinity_enabled')) == '1';
    if (_appliedAutoAffinity == enabled) return;
    final status = await provider.configureAutoAffinity(enabled);
    if (status.autoAffinityEnabled != enabled) {
      throw StateError('TTS 推理配置没有切换到请求的模式');
    }
    _appliedAutoAffinity = enabled;
  }

  Future<TtsStatus> status() async {
    // Status is observational. Apply the saved profile only on an explicit
    // initialization or a real generation, never while entering a settings page.
    return provider.status();
  }

  Future<TtsStatus> setAutoAffinity(bool enabled) async {
    await stop();
    final status = await provider.configureAutoAffinity(enabled);
    if (status.autoAffinityEnabled != enabled) {
      throw StateError('TTS 推理配置切换失败');
    }
    await db.setSetting('tts_auto_affinity_enabled', enabled ? '1' : '0');
    _appliedAutoAffinity = enabled;
    return status;
  }

  Future<TtsStatus> verifyArtifacts() async {
    // Integrity verification is independent of CPU affinity.
    return provider.verifyArtifacts();
  }

  Future<TtsStatus> initialize({
    ChatLanguage language = ChatLanguage.chinese,
  }) async {
    await _ensureRuntimeProfile();
    final result = await provider.initialize(language: language);
    if (result.initialized) await _applyPlaybackSettings();
    return result;
  }

  Future<TtsStatus> diagnose({
    ChatLanguage language = ChatLanguage.chinese,
  }) async {
    await _ensureRuntimeProfile();
    final result = await provider.diagnose(language: language);
    if (result.initialized) await _applyPlaybackSettings();
    return result;
  }

  Future<TtsStatus> importChineseRoberta(String path) async {
    // Import can run even when the playback profile cannot be configured.
    return provider.importChineseRoberta(path);
  }

  Future<void> _applyPlaybackSettings() async {
    final speed = TtsPlaybackTuning.speedFromSetting(
      await db.getSetting('tts_speed'),
    );
    final volume = TtsPlaybackTuning.volumeFromSetting(
      await db.getSetting('tts_volume'),
    );
    final pitchSemitones = TtsPlaybackTuning.pitchSemitonesFromSetting(
      await db.getSetting('tts_pitch_semitones'),
    );
    final pitch = await _pitchRatioForCurrentForm(pitchSemitones);
    await provider.setSpeed(speed);
    await provider.setPitch(pitch);
    await provider.setVolume(volume);
  }

  /// Both preview and ordinary chat enter through the same playback settings.
  /// This only changes AudioTrack pitch; it never starts or reconfigures ONNX.
  Future<void> applyPitchForCurrentForm(double selectedSemitones) async {
    await provider.setPitch(
      await _pitchRatioForCurrentForm(selectedSemitones),
    );
  }

  Future<double> _pitchRatioForCurrentForm(double selectedSemitones) async {
    final qForm = qFormOverride != null
        ? await qFormOverride!()
        : (await PlayfulFormStore(db).load()).qForm;
    return TtsPlaybackTuning.pitchRatioForForm(
      selectedSemitones,
      qForm: qForm,
    );
  }

  @override
  Future<String?> prepareText(
    String visibleText, {
    bool manual = false,
    ChatLanguage language = ChatLanguage.chinese,
  }) async {
    final settings = await _prepareSettings(
      manual: manual,
      language: language,
    );
    if (settings == null) return null;
    final spoken = processor.process(
      visibleText,
      language: language,
      replacements: settings.replacements,
      scope: settings.scope,
    );
    return spoken.isEmpty ? null : spoken;
  }

  @override
  Future<List<TtsPreparedUnit>> prepareUnits(
    String visibleText, {
    bool manual = false,
    ChatLanguage language = ChatLanguage.chinese,
  }) async {
    final settings = await _prepareSettings(
      manual: manual,
      language: language,
    );
    if (settings == null) return const <TtsPreparedUnit>[];
    return processor.processUnits(
      visibleText,
      language: language,
      replacements: settings.replacements,
      scope: settings.scope,
    );
  }

  @override
  Future<TtsPreparedUnit?> prepareUnit(
    String visibleText, {
    required TtsSpeechRole role,
    bool manual = false,
    ChatLanguage language = ChatLanguage.chinese,
  }) async {
    final settings = await _prepareSettings(
      manual: manual,
      language: language,
    );
    if (settings == null ||
        (settings.scope == TtsReadingScope.dialogueOnly &&
            role == TtsSpeechRole.narration)) {
      return null;
    }
    final unit = processor.processUnit(
      visibleText,
      role: role,
      language: language,
      replacements: settings.replacements,
    );
    return unit.text.isEmpty ? null : unit;
  }

  Future<({
    Map<String, String> replacements,
    TtsReadingScope scope,
  })?> _prepareSettings({
    required bool manual,
    required ChatLanguage language,
  }) async {
    if ((await db.getSetting('tts_enabled')) == '0') return null;
    if (!manual && (await db.getSetting('auto_tts')) == '0') return null;
    if (await isSilentOrVibrate()) return null;

    try {
      final status = await provider.status();
      if (!status.available) return null;
      if (!status.initialized) {
        final initialized = await initialize(language: language);
        if (!initialized.initialized) {
          await _recordError(
            initialized.detail.isEmpty
                ? 'Genie TTS 前端初始化失败（${language.key}）'
                : initialized.detail,
          );
          return null;
        }
      } else {
        final prepared = await provider.prepareLanguage(language);
        if (!prepared.initialized) {
          await _recordError(
            prepared.detail.isEmpty
                ? 'Genie TTS 前端切换失败（${language.key}）'
                : prepared.detail,
          );
          return null;
        }
        await _applyPlaybackSettings();
      }
      final replacements = processor.decodeReplacementJson(
        await db.getSetting('tts_replacements_json'),
      );
      return (
        replacements: replacements,
        scope: TtsReadingScope.fromSetting(
          await db.getSetting('tts_reading_scope'),
        ),
      );
    } catch (e) {
      await _recordError(e.toString());
      return null;
    }
  }

  @override
  Future<Uint8List?> generatePrepared(
    String spokenText, {
    TtsEmotionCue? emotion,
    ChatLanguage language = ChatLanguage.chinese,
    TtsVoiceMode voice = TtsVoiceMode.daily,
    int segmentIndex = -1,
  }) async {
    if (spokenText.trim().isEmpty) return null;
    try {
      final audio = await provider.generate(
        spokenText.trim(),
        emotion: emotion,
        language: language,
        voice: voice,
        segmentIndex: segmentIndex,
      );
      if (audio == null || audio.isEmpty) {
        await _recordError('语音合成未返回音频');
        return null;
      }
      return audio;
    } catch (e) {
      await _recordError(e.toString());
      return null;
    }
  }

  Future<void> _playbackStep(Future<void> Function() action) async {
    try {
      await action();
    } catch (error) {
      // The ringer may change between synthesis and playback.
      if (!await isSilentOrVibrate()) await _recordError(error.toString());
      rethrow;
    }
  }

  @override
  Future<void> beginPlayback() => _playbackStep(provider.beginAudioStream);

  @override
  Future<void> enqueuePlayback(
    Uint8List wavBytes, {
    double speedMultiplier = 1.0,
  }) async {
    if (wavBytes.isEmpty) return;
    await _playbackStep(() => provider.enqueueAudio(
      wavBytes,
      speedMultiplier: speedMultiplier,
    ));
  }

  @override
  Future<void> finishPlayback() async {
    await _playbackStep(provider.finishAudioStream);
    // Completing one of several chunks does not clear another chunk's error.
    if (!_failed) await _recordError('');
  }

  @override
  Future<void> enqueuePresented(Uint8List wavBytes, {required double speedMultiplier,
    required int textStart, required int textLength, required String fingerprint,
    required String language}) async {
    final native = provider;
    if (native is NativeTtsProvider) {
      await _playbackStep(() => native.enqueuePresentedAudio(wavBytes, speedMultiplier: speedMultiplier,
        textStart: textStart, textLength: textLength, fingerprint: fingerprint, language: language));
    } else {
      await enqueuePlayback(wavBytes, speedMultiplier: speedMultiplier);
    }
  }

  /// One-shot convenience used by proactive speech. It deliberately routes
  /// through the same A2 scheduler as chat, never through the old serial path.
  Future<bool> speak(
    String visibleText, {
    bool manual = false,
    bool requireComplete = false,
    Future<void>? leadIn,
    TtsEmotionCue? emotion,
    String? ownerId,
    ChatLanguage language = ChatLanguage.chinese,
    bool? formForPlayback,
    Future<void> Function(PlaybackIntent)? leadInFactory,
    Future<bool> Function()? canContinue,
  }) async {
    final queue = TtsPlaybackQueue(service: this);
    PlaybackIntent? requested;
    try {
      final intent = queue.createIntent(formForPlayback: formForPlayback, ownerId: ownerId,
          canContinue: canContinue);
      requested = intent;
      final preparedLeadIn = leadInFactory?.call(intent) ?? leadIn;
      await queue.playText(
        visibleText,
        formForPlayback: formForPlayback,
        intent: intent,
        manual: manual,
        leadIn: preparedLeadIn,
        emotion: emotion,
        ownerId: ownerId,
        language: language,
      );
      await queue.waitUntilIdle();
      return intent.valid && (requireComplete ? queue.playedAll : queue.playedAny);
    } catch (e) {
      if (requested != null && requested.valid) {
        try {
          final owned = await requested.service;
          if (owned is TtsService) await owned._recordError(e.toString());
        } catch (_) {
          // Claim errors were already handled in openPlaybackSession.
        }
      }
      await queue.stop();
      return false;
    }
  }

  Future<bool> preview(
    String visibleText, {
    ChatLanguage language = ChatLanguage.chinese,
  }) async =>
      speak(visibleText, manual: true, language: language);

  Future<void> _recordError(String value, {Object? claim}) async {
    final owner = claim ?? _claim;
    bool current() => identical(owner, _latestClaim[db]);
    if (!current() || value.contains('stale_playback_owner') ||
        value.contains('playback_superseded')) return;
    if (value.isNotEmpty) _failed = true;
    final text = value.length <= 320 ? value : value.substring(0, 320);
    try {
      final native = provider;
      if (native is NativeTtsProvider && playbackLease != null) {
        final lease = (await native.playbackSnapshot())['lease'];
        if (lease != null && lease != playbackLease) return;
      }
      final sql = await db.database;
      await sql.transaction((txn) async {
        if (!current()) return;
        if (text.isEmpty) {
          await txn.rawUpdate("UPDATE settings SET value='' WHERE key='last_tts_error' AND value<>''");
        } else {
          await txn.rawInsert('INSERT OR REPLACE INTO settings (key, value) VALUES (?, ?)',
              ['last_tts_error', text]);
        }
      });
    } catch (_) {
      // Voice diagnostics are best-effort. A SQLite/settings error here must
      // never turn optional speech into a chat/proactive failure.
    }
  }

  @override
  Future<void> stop() {
    if (_claim == null || identical(_claim, _latestClaim[db])) _latestClaim[db] = null;
    return provider.stop();
  }
  Future<void> pause() => provider.pause();
  Future<void> resume() => provider.resume();
  Future<void> setSpeed(double value) => provider.setSpeed(value);
  Future<void> setPitch(double value) => provider.setPitch(value);
  Future<void> setVolume(double value) => provider.setVolume(value);
}
