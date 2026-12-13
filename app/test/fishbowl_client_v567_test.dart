import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  late IslandClient client;
  late Future<http.Response> Function(http.Request) handle;
  final sent = <http.Request>[];
  const album = 'al_0123456789abcdef';
  setUp(() {
    sent.clear();
    client = IslandClient(
      open: () => MockClient((r) async {
        sent.add(r);
        return handle(r);
      }),
    );
  });
  test('check active island separately from old status prose', () {
    final detail = islandStatus({
      'fish_id': 'self',
      'outside_state': 'in_town',
      'now_line': '在家歇着，没在镇上哪个地方',
      'isle': {'open': true, 'here': true, 'hint': '在岛上'},
    });
    expect(detail['now'], '在鱼缸岛上');
    expect(detail['isleHere'], true);
    expect(detail['isleOpen'], true);
    expect(islandStatus({'fish_id': 'self'})['isleHere'], isNull);
    expect(
      islandStatus({
        'fish_id': 'self',
        'isle': {'here': false},
      })['isleHere'],
      false,
    );
    expect(
      islandReceipt({
        'receipt_id': 1,
        'ts': 1794012345.2,
        'facts': '到达镜湖',
        'ok': true,
        'state': 'done',
      }, 'self')?['detail'],
      '到达镜湖',
    );
  });

  test(
    'album fetch never uses owner credentials, redirects, arbitrary hosts or non-images',
    () async {
      handle = (r) async => http.Response.bytes(
        [1, 2],
        200,
        headers: {'Content-Type': 'image/png'},
      );
      expect(await client.albumFile(album), [1, 2]);
      final req = sent.single;
      expect(
        req.url.toString(),
        'https://fishbowltown.com/town/api/album/$album/file',
      );
      expect(req.headers['authorization'], isNull);
      expect(req.followRedirects, false);
      await expectLater(
        client.albumFile('../$album'),
        throwsA(isA<IslandError>()),
      );
      handle = (r) async => http.Response('wrong type', 200);
      await expectLater(client.albumFile(album), throwsA(isA<IslandError>()));
      handle = (r) async => http.Response(
        '',
        302,
        headers: {'location': 'https://example.invalid'},
      );
      await expectLater(client.albumFile(album), throwsA(isA<IslandError>()));
      expect(sent, hasLength(3));
    },
  );
}
