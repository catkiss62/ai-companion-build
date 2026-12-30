import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../database/app_database.dart';
import '../diagnostics/jev_usage_log.dart';
import '../storage/secure_config.dart';
import 'generation_cancellation.dart';

/// Optional last check for a request whose input can expire while reading
/// credentials. Ordinary decision batches use the existing cancellation token.
class JevRequestToken extends GenerationCancellationToken {
  Future<bool> Function()? beforeSend;
}

/// The single OpenRouter transport for short, closed-set decisions.
///
/// This is NOT a chat/completions model. A caller sends one small state and
/// independent typed questions to /api/alpha/decisions. Null means that the
/// caller must run its original DeepSeek classifier: only transport or malformed
/// responses are failures. A valid, uncertain answer remains a Jev decision.
class JevDecisionGateway {
  const JevDecisionGateway({
    this.clientFactory = http.Client.new,
    this.enabledReader,
    this.keyReader,
  });

  static const instance = JevDecisionGateway();
  static const model = 'typesafe/jev-1.13';
  static const endpoint = 'https://openrouter.ai/api/alpha/decisions';

  /// Direct requests and accepted invitations authorize the same planning gate.
  /// Compare that direction before deciding which authorization label won.
  static String? resolveCedarGroup(String lane, String question,
      Map<String, double> distribution) {
    if (lane != 'chat_intimacy_route' || question != 'cedar') return null;
    const execution = {'act_now', 'accept'};
    final groups = <String, double>{};
    for (final entry in distribution.entries) {
      final group = execution.contains(entry.key) ? 'execute' : entry.key;
      groups[group] = (groups[group] ?? 0) + entry.value;
    }
    final ranked = groups.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    if (ranked.isEmpty) return 'chat';
    if (ranked.first.key != 'execute') return ranked.first.key;
    final labels = distribution.entries
        .where((entry) => execution.contains(entry.key)).toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    return labels.first.key;
  }

  final http.Client Function() clientFactory;
  final Future<bool> Function()? enabledReader;
  final Future<String?> Function()? keyReader;

  /// Probabilities select meanings, not heat intensity. Uncertainty between
  /// two kinds of play must not erase their shared evidence for play.
  static String? resolvePlayfulGroup(String lane, String question,
      Map<String, double> distribution) {
    final user = (lane == 'chat_intimacy_route' || lane == 'immersive_playful_route') &&
        question == 'interaction';
    final self = lane == 'chat_playful_self' && question == 'route';
    if (!user && !self) return null;
    final positive = user ? const {'light', 'mutual', 'strong'} : const {'playful', 'strong'};
    final neutral = user ? 'ordinary' : 'none';
    final groups = <String, double>{};
    for (final entry in distribution.entries) {
      final group = positive.contains(entry.key) ? 'play' : entry.key;
      groups[group] = (groups[group] ?? 0) + entry.value;
    }
    final ranked = groups.entries.toList()..sort((a, b) => b.value.compareTo(a.value));
    if (ranked.isEmpty) return neutral;
    if (ranked.first.key != 'play') return ranked.first.key;
    final levels = distribution.entries.where((e) => positive.contains(e.key)).toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    return levels.first.key;
  }

  static bool ambiguousChoice(String lane, String question,
      Map<String, double> probabilities) {
    final cedar = lane == 'chat_intimacy_route' && question == 'cedar';
    final user = (lane == 'chat_intimacy_route' || lane == 'immersive_playful_route') && question == 'interaction';
    final self = lane == 'chat_playful_self' && question == 'route';
    final peers = cedar ? const {'act_now', 'accept'}
        : user ? const {'light', 'mutual', 'strong'}
        : self ? const {'playful', 'strong'} : const <String>{};
    final groups = <String, double>{};
    for (final e in probabilities.entries) {
      final key = peers.contains(e.key) ? '__same_direction' : e.key;
      groups[key] = (groups[key] ?? 0) + e.value;
    }
    final ranked = groups.values.toList()..sort((a,b)=>b.compareTo(a));
    if (ranked.isEmpty) return true;
    final reported = probabilities.values.fold<double>(0, (a,b)=>a+b);
    // Sparse responses remain usable. Unreported mass is an upper bound on a
    // competing direction, never evidence for a fabricated neutral answer.
    final missing = reported < 1 ? 1 - reported : 0.0;
    final runnerUp = ranked.length > 1 && ranked[1] > missing ? ranked[1] : missing;
    return ranked.first - runnerUp <= .10 + 1e-9;
  }

  Future<String?> choose({
    required Object state,
    required String instruction,
    required Map<String, String> options,
    GenerationCancellationToken? cancellationToken,
    String usageLane = 'jev_short_route',
    Map<String, JevChoiceDecision>? decisionDetails,
  }) async {
    final results = await chooseMany(
      state: state,
      questions: <String, JevChoiceQuestion>{
        'route': JevChoiceQuestion(instruction, options),
      },
      cancellationToken: cancellationToken,
      usageLane: usageLane,
      decisionDetails: decisionDetails,
    );
    return results?['route'];
  }

  Future<Map<String, String>?> chooseMany({
    required Object state,
    required Map<String, JevChoiceQuestion> questions,
    GenerationCancellationToken? cancellationToken,
    String usageLane = 'jev_short_route',
    Map<String, JevChoiceDecision>? decisionDetails,
  }) async {
    decisionDetails?.clear();
    cancellationToken?.throwIfCancelled();
    final started = Stopwatch()..start();
    String key;
    try {
      if (!(await (enabledReader ?? SecureConfig.instance.readJevEnabled)())) {
        await _record(usageLane, 'disabled', started);
        return null;
      }
      key = (await (keyReader ?? SecureConfig.instance.readOpenRouterApiKey)())
              ?.trim() ??
          '';
      if (key.isEmpty || questions.isEmpty) {
        await _record(usageLane, 'missing_key', started);
        return null;
      }
      if (cancellationToken is JevRequestToken) {
        final check = cancellationToken.beforeSend;
        if (check != null && !await check()) return null;
      }
    } catch (_) {
      await _record(usageLane, 'config_error', started);
      return null;
    }
    cancellationToken?.throwIfCancelled();
    final questionTrace = questions.map((key, question) => MapEntry(key,
        <String, Object?>{'instruction': question.instruction,
          'options': question.options}));
    final requestTrace = <String, Object?>{
      'state': state,
      'questions': questionTrace,
    };
    final client = clientFactory();
    try {
      final response = await cancelWithToken(
        client
            .post(
              Uri.parse(endpoint),
              headers: <String, String>{
                'Authorization': 'Bearer $key',
                'Content-Type': 'application/json',
              },
              body: jsonEncode(<String, Object?>{
                'model': model,
                'state': state,
                'questions': questions.map((name, question) => MapEntry(
                  name,
                  <String, Object?>{
                    'type': 'choice',
                    'instructions': question.instruction,
                    'criteria': question.options,
                  },
                )),
              }),
            )
            .timeout(const Duration(seconds: 8)),
        cancellationToken,
      );
      cancellationToken?.throwIfCancelled();
      if (response.statusCode != 200) {
        await _record(usageLane, 'http_${response.statusCode}', started,
            request: requestTrace);
        return null;
      }
      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is! Map) {
        await _record(usageLane, 'invalid_response', started,
            request: requestTrace);
        return null;
      }
      final answers = decoded['answers'];
      if (answers is! Map) {
        await _record(usageLane, 'invalid_answers', started,
            usage: decoded['usage'], request: requestTrace);
        return null;
      }
      final results = <String, String>{};
      final answerTrace = <String, Object?>{};
      final details = <String, JevChoiceDecision>{};
      var uncertainDecisions = false;
      questionLoop: for (final entry in questions.entries) {
        final category = switch (entry.key) {
          'mode' => 'mode',
          'interaction' => 'interaction',
          'initiative' => 'initiative',
          'route' when usageLane == 'chat_playful_self' => 'self',
          _ => 'other',
        };
        final answer = answers[entry.key];
        if (answer is! Map || answer['type'] != 'choice') {
          if (entry.value.optional) { answerTrace[entry.key] = {'status': 'optional_missing'}; continue; }
          await _record(usageLane, 'invalid_answer_$category', started,
              usage: decoded['usage'], request: requestTrace,
              answers: answerTrace);
          return null;
        }
        final selected = answer['choice'];
        final confidence = answer['confidence'];
        final probabilities = answer['probabilities'];
        if (selected is! String || !entry.value.options.containsKey(selected) ||
            confidence is! num || !confidence.isFinite || confidence < 0 ||
            confidence > 1 ||
            probabilities is! Map || probabilities[selected] is! num ||
            (probabilities[selected] as num) < 0 ||
            (probabilities[selected] as num) > 1) {
          if (entry.value.optional) { answerTrace[entry.key] = {'status': 'optional_invalid'}; continue; }
          await _record(usageLane, 'invalid_answer_$category', started,
              usage: decoded['usage'], request: requestTrace,
              answers: answerTrace);
          return null;
        }
        final distribution = <String, double>{};
        for (final option in entry.value.options.keys) {
          final value = probabilities[option];
          // Some valid Jev responses report only the chosen probability.
          // Preserve that sparse answer instead of buying a DeepSeek retry;
          // a close-race rule needs at least two reported options.
          if (value == null && !probabilities.containsKey(option)) continue;
          if (value is! num || !value.isFinite || value < 0 || value > 1) {
            if (entry.value.optional) { answerTrace[entry.key] = {'status': 'optional_invalid_probability'}; continue questionLoop; }
            await _record(usageLane, 'invalid_answer_$category', started,
                usage: decoded['usage'], request: requestTrace,
                answers: answerTrace);
            return null;
          }
          distribution[option] = value.toDouble();
        }
        final ranked = distribution.entries.toList()
          ..sort((a, b) => b.value.compareTo(a.value));
        final close = ranked.length > 1 &&
            ranked[0].value - ranked[1].value <= 0.10 + 1e-9;
        final highest = ranked.first.key;
        final cedarGrouped = resolveCedarGroup(usageLane, entry.key, distribution);
        final grouped = cedarGrouped ??
            resolvePlayfulGroup(usageLane, entry.key, distribution);
        final semanticChoice = grouped ?? highest;
        // Domain evidence policies (e.g. memory injury admission) remain separate
        // from classification. No generic close-race rule may invent a third label.
        final applied = entry.value.resolve?.call(distribution) ?? semanticChoice;
        final decision = JevChoiceDecision(choice: semanticChoice,
          probabilities: Map.unmodifiable(distribution),
          ambiguous: ambiguousChoice(usageLane, entry.key, distribution));
        details[entry.key] = decision;
        uncertainDecisions = uncertainDecisions || decision.ambiguous;
        results[entry.key] = applied;
        answerTrace[entry.key] = <String, Object?>{
          'choice': selected,
          'highest_probability_choice': highest,
          'confidence': confidence,
          'probabilities': distribution,
          'probabilities_complete':
              distribution.length == entry.value.options.length,
          'close': close,
          'semantic_choice': semanticChoice,
          'ambiguous': decision.ambiguous,
          'applied': applied,
          if (entry.value.resolve != null) 'consumer_evidence_policy': true,
          if (grouped != null) 'decision_policy': cedarGrouped != null
              ? 'cedar_authorization_group_v1' : 'playful_semantic_groups_v2',
        };
      }
      decisionDetails?.addAll(details);
      await _record(usageLane,
          uncertainDecisions ? 'used_with_uncertainty' : 'used', started,
          usage: decoded['usage'], request: requestTrace, answers: answerTrace);
      return results;
    } on GenerationCancelledByUserException {
      rethrow;
    } catch (_) {
      // Includes invalid key, insufficient balance, timeout and bad JSON.
      // The original DeepSeek path owns the next decision and its error policy.
      await _record(usageLane, 'network_or_decode_error', started,
          request: requestTrace);
      return null;
    } finally {
      client.close();
    }
  }

  /// Locally exported diagnostics preserve the actual questions, state and
  /// answer distribution so the owner can audit semantic quality. Credentials
  /// and HTTP headers are never part of this trace.
  Future<void> _record(String lane, String status, Stopwatch started,
      {Object? usage, Object? request, Object? answers}) async {
    try {
      final db = AppDatabase.instance;
      final counts = usage is Map ? usage : const <String, Object?>{};
      await JevUsageLog.append(await db.database, <String, Object?>{
        'lane': lane,
        'status': status,
        'input_tokens': (counts['input_tokens'] as num?)?.toInt() ?? 0,
        'output_tokens': (counts['output_tokens'] as num?)?.toInt() ?? 0,
        'cost_usd': (counts['cost'] as num?)?.toDouble() ?? 0,
        'elapsed_ms': started.elapsedMilliseconds,
        'at': DateTime.now().millisecondsSinceEpoch,
        if (request != null) 'request': request,
        if (answers != null) 'answers': answers,
      });
    } catch (_) {
      // Accounting must not affect the decision or its DeepSeek fallback.
    }
  }
}

class JevChoiceQuestion {
  const JevChoiceQuestion(this.instruction, this.options, {this.optional = false, this.resolve});
  final String Function(Map<String, double>)? resolve;
  final bool optional;
  final String instruction;
  final Map<String, String> options;
}

/// Semantic winner and uncertainty are distinct. Callers may defer an action
/// without pretending a low-probability none/chat option won the classification.
class JevChoiceDecision {
  const JevChoiceDecision({required this.choice, required this.probabilities,
    required this.ambiguous});
  final String choice;
  final Map<String, double> probabilities;
  final bool ambiguous;
}
