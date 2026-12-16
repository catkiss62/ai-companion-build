import 'dart:async';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import '../../core/ai/model_profile.dart';
import '../../core/ai/third_channel_config.dart';
import '../../core/ai/third_channel_models.dart';

typedef ModelListInput = ({String endpoint, String apiKey, String model});

/// Reuse the bounded, no-redirect OpenAI catalogue reader. Its address and
/// credential are supplied together by the caller, never read from lane three.
Future<List<String>> fetchFirstChannelModels(
  ModelListInput input,
  http.Client client,
) async {
  if (input.apiKey.trim().isEmpty) {
    throw const FormatException('请先填写该接口的 API Key。');
  }
  final uri = Uri.tryParse(input.endpoint.trim());
  if (uri == null || !const {'http', 'https'}.contains(uri.scheme) ||
      uri.host.isEmpty || uri.userInfo.isNotEmpty || uri.hasQuery || uri.hasFragment ||
      !uri.path.replaceFirst(RegExp(r'/+$'), '').endsWith('/chat/completions')) {
    throw const FormatException('无法从该地址确定模型列表地址，请手填模型 ID。');
  }
  final models = await fetchThirdChannelModels(
    ThirdChannelConfig(baseUrl: uri.toString(), apiKey: input.apiKey),
    client,
  );
  final ids = models.where((id) => id != DeepSeekModelProfile.custom.apiName).toList();
  if (ids.isEmpty) throw const FormatException('当前接口未返回可用的模型 ID。');
  return ids;
}

/// Session-only cache, scoped to one field and its current address/key pair.
/// A failed refresh must not clear the selected ID or suggest a different key's models.
class FirstChannelModelList extends StatefulWidget {
  const FirstChannelModelList({
    super.key,
    required this.label,
    required this.read,
    required this.onSelected,
    this.clientFactory,
  });

  final String label;
  final ValueGetter<ModelListInput> read;
  final ValueChanged<String> onSelected;
  final http.Client Function()? clientFactory;

  @override
  State<FirstChannelModelList> createState() => _FirstChannelModelListState();
}

class _FirstChannelModelListState extends State<FirstChannelModelList> {
  http.Client? _client;
  ModelListInput? _last;
  List<String> _models = const [];

  Future<void> _choose() async {
    if (_client != null) return;
    final input = widget.read();
    final client = widget.clientFactory?.call() ?? http.Client();
    setState(() => _client = client);
    final previous = _last;
    if (previous?.apiKey != input.apiKey || previous?.endpoint != input.endpoint) {
      _last = null;
      _models = const [];
    }
    String? error;
    try {
      final models = await fetchFirstChannelModels(input, client);
      if (!mounted || widget.read() != input) return;
      _last = input;
      _models = models;
    } on FormatException catch (e) {
      error = e.message;
    } on TimeoutException {
      error = '获取模型列表超时。';
    } catch (_) {
      error = '暂时无法获取模型列表。';
    } finally {
      client.close();
      if (mounted) setState(() => _client = null);
    }
    if (!mounted || widget.read() != input) return;
    final ids = _models;
    final message = error == null
        ? '选择后填入模型 ID，保存后生效。可用权限请以连接测试为准。'
        : ids.isEmpty ? error : '$error 以下为上次获取的列表。';
    final selected = await showDialog<String>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(widget.label),
        content: SizedBox(width: 360, child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(message),
            if (ids.isNotEmpty) Flexible(child: SizedBox(
              height: (ids.length * 56.0).clamp(56.0, 340.0).toDouble(),
              child: ListView.builder(
                itemCount: ids.length,
                itemBuilder: (_, i) => ListTile(
                  title: Text(ids[i]),
                  selected: ids[i] == input.model.trim(),
                  onTap: () => Navigator.pop(dialog, ids[i]),
                ),
              ),
            )),
          ],
        )),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog), child: const Text('取消')),
        ],
      ),
    );
    if (mounted && selected != null && widget.read() == input) {
      widget.onSelected(selected);
    }
  }

  @override
  void dispose() {
    _client?.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => TextButton.icon(
    onPressed: _client == null ? _choose : null,
    icon: _client == null
        ? const Icon(Icons.cloud_download_outlined)
        : const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2)),
    label: Text(_client == null ? '从服务器获取模型' : '正在获取…'),
  );
}
