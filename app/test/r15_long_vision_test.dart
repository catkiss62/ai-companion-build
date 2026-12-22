import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:ai_companion_localfirst/core/agent/work_image_reference.dart';
import 'package:ai_companion_localfirst/core/ai/generation_cancellation.dart';
import 'package:ai_companion_localfirst/core/ai/model_profile.dart';
import 'package:ai_companion_localfirst/core/ai/qwen_vision_client.dart';
import 'package:ai_companion_localfirst/core/ai/vision_excerpt.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/media/chat_image_tiles.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<Uint8List> _capture(int w, int h, {bool dense = false}) async {
  // Distinct first, middle and final lines, with incompressible content in
  // between when testing overflow of the real six MiB envelope.
  final pixels = Uint8List(w * h * 4);
  var seed = 12345;
  for (var y = 0; y < h; y++) {
    final band = y < 24 ? 0 : (y - h ~/ 2).abs() < 16 ? 1 : y >= h - 24 ? 2 : -1;
    for (var x = 0; x < w; x++) {
      final pos = (y * w + x) * 4;
      if (band >= 0) {
        pixels[pos + band] = 255;
      } else if (dense) {
        seed = (1664525 * seed + 1013904223) & 0xffffffff;
        pixels[pos] = seed >> 8;
        pixels[pos + 1] = seed >> 16;
        pixels[pos + 2] = seed >> 24;
      }
      pixels[pos + 3] = 255;
    }
  }
  final ready = Completer<ui.Image>();
  ui.decodeImageFromPixels(pixels, w, h, ui.PixelFormat.rgba8888, ready.complete);
  final image = await ready.future;
  try {
    final data = (await image.toByteData(format: ui.ImageByteFormat.png))!;
    return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  } finally {
    image.dispose();
  }
}

Future<void> _checkLine(Uint8List bytes, int line) async {
  final codec = await ui.instantiateImageCodec(bytes);
  try {
    final image = (await codec.getNextFrame()).image;
    try {
      final rgba = (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
      final y = [2, image.height ~/ 2, image.height - 3][line];
      final pos = (y * image.width + image.width ~/ 2) * 4;
      expect(rgba.getUint8(pos + line), greaterThan(245));
      expect(rgba.getUint8(pos + (line + 1) % 3), lessThan(10));
    } finally {
      image.dispose();
    }
  } finally {
    codec.dispose();
  }
}

http.Response _reply(Map<String, Object> value) =>
    http.Response.bytes(utf8.encode(jsonEncode({
      'choices': [
        {'finish_reason': 'stop', 'message': {'content': jsonEncode(value)}},
      ],
    })), 200);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('dense capture keeps all three ordered regions within the byte limit', () async {
    final png = await _capture(1080, 3600, dense: true);
    expect(png.length, greaterThan(ChatImageTiles.detailByteLimit));
    var reduced = 0;
    final tiles = await ChatImageTiles.render(png, 1080, 3600,
        onReduced: () => reduced++);
    expect(reduced, 1);
    expect(tiles, hasLength(3));
    expect(tiles.fold<int>(0, (sum, b) => sum + b.length),
        lessThanOrEqualTo(6 * 1024 * 1024));
    for (var i = 0; i < tiles.length; i++) {
      await _checkLine(tiles[i], i);
    }
  });

  test('compact capture keeps resolution and makes one ordered vision request', () async {
    final png = await _capture(72, 3600);
    final tiles = await ChatImageTiles.render(png, 72, 3600,
        onReduced: () => fail('small PNG tiles must stay at original resolution'));
    expect(tiles, hasLength(3));
    var requests = 0;
    final client = QwenVisionClient(chatImage: true, detailed: true, detailTiles: tiles,
        client: MockClient((request) async {
      requests++;
      final body = jsonDecode(request.body) as Map;
      final content = (body['messages'] as List).last['content'] as List;
      final urls = content.where((e) => e['type'] == 'image_url')
          .map((e) => e['image_url']['url']).toList();
      expect(urls, [for (final b in [png, ...tiles]) 'data:image/png;base64,${base64Encode(b)}']);
      return _reply({'summary': '长截图', 'visible_text': '开始${'行' * 7000}结论通过',
          'text_complete': true});
    }));
    addTearDown(client.close);
    final result = await client.observeBytes(apiKey: 'test', endpoint: 'https://example.invalid',
        model: 'test', imageBytes: png);
    expect(requests, 1);
    expect(result.summary, contains('结论通过'));
    expect(result.summary, contains('未确认完整'));
    expect(result.albumSummary, '长截图');
  });

  test('work answers can distinguish dense images by the last line without extra requests', () async {
    sqfliteFfiInit();
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    FlutterSecureStorage.setMockInitialValues({'deepseek_api_key': 'work-first'});
    final config = SecureConfig.forTesting(const FlutterSecureStorage());
    var requests = 0;
    for (final tail in ['结论通过', '结论拒绝']) {
      final ref = WorkImageReference('截图.png', Uint8List.fromList([137, 80, 78, 71]));
      final result = await ref.observe(db: db, config: config, endpoint: await config.readEndpoint(),
          model: DeepSeekModelProfile.fromApiName('work-custom'), goal: '读取末行',
          cancel: GenerationCancellationToken(), clientFactory: () => MockClient((_) async {
            requests++;
            return _reply({'summary': '报告${'字' * 3000}$tail'});
          }));
      expect(result, startsWith('【图文节选'));
      expect(result, contains('报告'));
      expect(result, endsWith(tail));
      expect(result.length, lessThanOrEqualTo(1800));
    }
    expect(requests, 2);
  });

  test('album excerpt retains the quoted focus, final text and uncertainty', () async {
    final client = QwenVisionClient(client: MockClient((_) async => _reply({
      'summary': '首页${'🌟' * 450}蓝鲸路${'🌟' * 1700}末行',
      'text_complete': false, 'uncertainty': '小字无法确认',
    })));
    addTearDown(client.close);
    const question = '观察重点：请读“蓝鲸路”附近的文字';
    final output = await client.readDocumentBytes(apiKey: 'test', endpoint: 'https://example.invalid',
        model: 'test', imageBytes: Uint8List.fromList([137, 80, 78, 71]), caption: question);
    final value = VisionExcerpt.bounded(output.summary, focus: question);
    for (final text in ['首页', '蓝鲸路', '末行', '小字无法确认', '未确认完整', '省略部分文字']) {
      expect(value, contains(text));
    }
    expect(value.length, lessThanOrEqualTo(1800));
    expect(utf8.decode(utf8.encode(value)), value);
    expect(VisionExcerpt.bounded('普通图片'), '普通图片');
  });
}
