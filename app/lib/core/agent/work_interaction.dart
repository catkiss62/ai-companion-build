import 'dart:convert';

import 'package:crypto/crypto.dart';
import '../database/app_database.dart';

class WorkQuestion implements Exception {
  const WorkQuestion(this.text, this.options);
  final String text;
  final List<String> options;
  static const name = 'work_ask_user';
  static const tool = {
    'type': 'function',
    'function': {
      'name': name,
      'description': '仅在关键决定缺少用户信息时提问。给出二至三个具体选项。一般细节自行决定。',
      'parameters': {
        'type': 'object',
        'properties': {
          'question': {'type': 'string'},
          'options': {'type': 'array', 'items': {'type': 'string'}, 'minItems': 2, 'maxItems': 3},
        },
        'required': ['question', 'options'],
      },
    },
  };

  static WorkQuestion? parse(Object? value) {
    if (value is! Map) return null;
    final question = value['question'];
    final options = value['options'];
    if (question is! String || question.trim().isEmpty || question.length > 400 ||
        options is! List || options.length < 2 || options.length > 3 ||
        options.any((s) => s is! String || s.trim().isEmpty || s.length > 120)) return null;
    final choices = options.cast<String>().map((s) => s.trim()).toSet().toList();
    return choices.length < 2 ? null : WorkQuestion(question.trim(), choices);
  }
  Map<String, Object?> toJson() => {'question': text, 'options': options};
}

class WorkQuizMemory {
  const WorkQuizMemory(this.key, this.content, this.at);
  final String key;
  final String content;
  final DateTime? at;

  static WorkQuizMemory? fromTurn(Map row) {
    final result = row['quizResult'];
    final order = row['orderId'] ?? row['id'];
    if (order is! String || order.isEmpty || result is! Map ||
        result['forUser'] == true || result['error'] != null ||
        !const {'已取得网页结果','已保存网页结果','已保存网页结果截图'}.contains(result['display'])) return null;
    final title = result['title'];
    final url = result['url'];
    if (title is! String || title.trim().isEmpty || url is! String) return null;
    final host = Uri.tryParse(url)?.host;
    if (host == null || host.isEmpty) return null;
    String excerpt(String s, int n) => String.fromCharCodes(s.trim().runes.take(n));
    final summary = result['summary'];
    final key = sha256.convert(utf8.encode(jsonEncode([order, url, title.trim()]))).toString();
    final stamp = row['at'];
    return WorkQuizMemory('work_quiz:$key',
        '用户让我在 $host 做网页测试，网站给我的结果是「${excerpt(title,160)}」。'
        '${summary is String && summary.trim().isNotEmpty && summary.trim() != title.trim() ? excerpt(summary,220) : ""}',
        stamp is int && stamp.abs() < 8640000000000000 ? DateTime.fromMillisecondsSinceEpoch(stamp) : null);
  }

  Future<bool> saved(AppDatabase db) async => (await (await db.database).query('memory_items',
      columns:['id'], where:'source = ? AND subject_key = ?', whereArgs:['work_quiz', key], limit:1)).isNotEmpty;

  Future<void> save(AppDatabase db) async {
    final database = await db.database;
    await database.transaction((txn) async {
      if ((await txn.query('memory_items', columns:['id'], where:'source = ? AND subject_key = ?',
          whereArgs:['work_quiz', key], limit:1)).isNotEmpty) return;
      final ok = await db.insertMemory(kind:'shared_experience', semanticType:'shared_experience',
          content:content, actorKey:'shared', temporalScope:'event', importance:.65, confidence:.9,
          source:'work_quiz', subjectKey:key, tags:['网页测试'], sourceObservedAt:at,
          evidenceMode:'append', isolateSourceIdentity:true, transaction:txn);
      if (!ok) throw StateError('记忆尚未保存');
    });
  }
}
