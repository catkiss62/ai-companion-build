import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'third_channel_config.dart';

/// Reads the OpenAI-compatible catalogue only when requested in settings.
Future<List<String>> fetchThirdChannelModels(
  ThirdChannelConfig config,
  http.Client client,
) async {
  if (!config.configured) {
    throw const FormatException('请先填写第三通道地址和 API Key。');
  }
  late final Uri uri;
  try {
    uri = config.modelsEndpoint;
  } on FormatException {
    throw const FormatException('请填写完整的 http(s) 网关地址。');
  }
  final abort = Completer<void>();
  Future<List<String>> read() async {
    final request =
        http.AbortableRequest('GET', uri, abortTrigger: abort.future)
          ..followRedirects = false
          ..headers.addAll({
            'Accept': 'application/json',
            'Authorization': 'Bearer ${config.apiKey.trim()}',
          });
    final response = await client.send(request);
    if (response.statusCode != 200) {
      final status = response.statusCode;
      if (status == 401 || status == 403) {
        throw FormatException('模型列表 HTTP $status，请检查当前 API Key 的访问权限。仍可手填模型名。');
      }
      throw FormatException('模型列表 HTTP $status，可继续手填模型名。');
    }
    final bytes = <int>[];
    await for (final chunk in response.stream) {
      if (bytes.length + chunk.length > 2 * 1024 * 1024) {
        throw const FormatException('模型列表过大，可继续手填模型名。');
      }
      bytes.addAll(chunk);
    }
    Object? body;
    try {
      body = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      throw const FormatException('网关返回的模型列表格式无法识别，可继续手填模型名。');
    }
    final data = body is Map ? body['data'] : null;
    if (data is! List) {
      throw const FormatException('网关未提供标准模型列表，可继续手填模型名。');
    }
    final ids = <String>{};
    for (final row in data) {
      final id = row is Map ? row['id'] : null;
      if (id is String && id.trim().isNotEmpty) ids.add(id.trim());
    }
    if (ids.isEmpty) {
      throw const FormatException('当前 Key 没有返回可选模型，可继续手填模型名。');
    }
    return ids.toList();
  }

  try {
    return await read().timeout(const Duration(seconds: 15));
  } finally {
    abort.complete();
  }
}
