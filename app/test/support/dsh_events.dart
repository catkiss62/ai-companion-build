import 'dart:convert';
import 'package:ai_companion_localfirst/core/fishbowl/dsh/transport.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';

// Inject one official callback at a time into the production HTTP bridge.
// No legacy client, scheduler, cursor, reservation or receipt logic lives here.
class DshTestTransport implements DshTransport {
  DshTestTransport({this.dispatch});
  final Future<Object?> Function(
    String key,
    String method,
    Map<String, dynamic> data,
    DshCallback callback,
  )?
  dispatch;
  @override
  Future<void> close(String key) async {}
  @override
  Future<Object?> request(
    String key,
    String method,
    Map<String, dynamic> data, {
    required DshCallback callback,
    Future<bool> Function()? cancelled,
    Duration? timeout,
  }) async {
    if (dispatch != null) return dispatch!(key, method, data, callback);
    if (method == 'tools') return {'tools': []};
    if (method == 'photoRate' || method == 'paintFile') {
      final rating = method == 'photoRate';
      final path = rating ? 'photo/rate' : 'paint_file';
      final result =
          await callback('fetch', {
                '__key': key,
                'url': 'https://api.fishbowltown.com/town/api/outside/$path',
                'method': 'POST',
                'credential': true,
                'headers': {'content-type': 'application/json'},
                'body': base64Encode(
                  utf8.encode(
                    jsonEncode({
                      'order_id': data['orderId'],
                      if (rating) 'score': data['score'],
                      if (!rating) ...{'n': data['n'], 'part': data['part']},
                    }),
                  ),
                ),
              }, () async => false)
              as Map;
      return jsonDecode(utf8.decode(base64Decode(result['body'] as String)));
    }
    if (method == 'setMode' && data['mode'] == 'sync') {
      final response =
          await callback('fetch', {
                '__key': key,
                'url':
                    'https://api.fishbowltown.com/town/api/outside/events?limit=50',
                'method': 'GET',
                'credential': true,
                'context': {'source': 'background'},
              }, () async => false)
              as Map;
      final raw = jsonDecode(
        utf8.decode(base64Decode(response['body'] as String)),
      );
      if (raw is Map &&
          raw['items'] is List &&
          (raw['items'] as List).isNotEmpty) {
        try {
          await callback('eventsCommitted', {
            '__key': key,
            'cursor': raw['next'],
          }, () async => false);
        } on IslandError {
          /* A binding or autonomy change invalidates this callback. */
        }
      }
      if (raw is Map && raw['cached'] == true) return {};
      if ((response['status'] as int) >= 400)
        throw IslandError('事件暂时不可读。', status: response['status'] as int);
      if (raw is Map && raw['ok'] == false) throw const IslandError('事件返回错误。');
    }
    return {};
  }
}

extension DshEventsHarness on IslandService {
  Future<void> syncEventsOnce({bool alsoReceipts = true}) async {
    final p = await dshProfile();
    if (p == null || p['enabled'] != true) return;
    final runner = IslandService(
      client: client,
      store: store,
      clock: clock,
      readCredential: readCredential,
      writeCredential: writeCredential,
      eraseCredential: eraseCredential,
      decide: decide,
      dshTransport: DshTestTransport(),
    );
    try {
      await runner.dshBackground(
        p['binding'] as String,
        'sync',
        cancelled: () async => false,
      );
    } finally {
      if (alsoReceipts) await syncReceiptsOnce(p['binding'] as String);
    }
  }
}
