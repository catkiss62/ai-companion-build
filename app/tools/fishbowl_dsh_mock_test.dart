// Offline interoperability smoke test. Use Node 24 and the pinned mock town.
// DSH_TOWN_ROOT=/path/to/dsh-fishbowl-town flutter test tools/fishbowl_dsh_mock_test.dart
// Tested with Ornn8/dsh-fishbowl-town de81d57, see assets/legal/fishbowl.txt.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../test/support/dsh_process.dart';

void main() {
  test(
    'DSH mock town accepts the Android receiver, short wake and structured visit',
    () async {
      final root = Platform.environment['DSH_TOWN_ROOT'];
      if (root == null) {
        fail(
          'Set DSH_TOWN_ROOT to your local copy of the official DSH plugin.',
        );
      }
      const code = 'fbo_offline_test';
      final server = await Process.start('python3', [
        '-I',
        '-c',
        """
import runpy,sys
town, server=runpy.run_path(sys.argv[1])['serve'](0,'$code')
print(server.server_port,flush=True)
server.serve_forever()
""",
        '$root/mock/mock_town.py',
      ]);
      addTearDown(() async {
        server.kill();
        await server.exitCode;
      });
      unawaited(server.stderr.drain<void>());
      final port = int.parse(
        await server.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .first
            .timeout(const Duration(seconds: 5)),
      );
      Uri local(String path, [String? query]) => Uri(
        scheme: 'http',
        host: '127.0.0.1',
        port: port,
        path: path,
        query: query,
      );
      final hits = <String>[];
      final sent = <Map>[];
      final io = http.Client();
      addTearDown(io.close);
      sqfliteFfiInit();
      final db = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          singleInstance: false,
          version: 13,
          onCreate: (db, _) => IslandStore.create(db),
        ),
      );
      addTearDown(db.close);
      String? credential;
      var wake = false;
      final node = OfflineNode();
      await node.open();
      addTearDown(node.dispose);
      final s = IslandService(
        dshTransport: node,
        store: IslandStore(open: () async => db),
        readCredential: () async => credential,
        writeCredential: (v) async {
          credential = v;
        },
        eraseCredential: () async {
          credential = null;
        },
        client: IslandClient(
          open: () => MockClient((req) async {
            expect(
              req.headers['authorization'] ?? req.headers['Authorization'],
              'Bearer $code',
            );
            hits.add('${req.method} ${req.url.pathSegments.last}');
            if (req.method == 'POST' && req.url.path.contains('/turns/')) {
              sent.add(jsonDecode(req.body));
            }
            final request =
                http.Request(
                    req.method,
                    local(
                      req.url.path,
                      req.method == 'GET' && req.url.path.endsWith('/turns')
                          ? req.url
                                .replace(
                                  queryParameters: {
                                    ...req.url.queryParameters,
                                    'wait': '1',
                                  },
                                )
                                .query
                          : req.url.hasQuery
                          ? req.url.query
                          : null,
                    ),
                  )
                  ..followRedirects = false
                  ..headers.addAll(req.headers)
                  ..bodyBytes = req.bodyBytes;
            return http.Response.fromStream(await io.send(request));
          }),
        ),
        decide:
            ({
              required messages,
              required lane,
              required cancelled,
              window,
              bool fixedHigh = false,
            }) async {
              expect(jsonEncode(messages), isNot(contains(code)));
              if (lane == 'fishbowl_visit') {
                return {
                  'say': '明天我给你带饭。',
                  'act': {'kind': 'promise', 'text': '带饭给你', 'due_days': 1},
                };
              }
              if (lane == 'fishbowl_agency') {
                return wake
                    ? {
                        'action': 'none',
                        'wake': {
                          'choice': 'plan',
                          'plan': {
                            'stops': [
                              {'go': 'B-0176', 'do': 'look', 'stay': 20},
                            ],
                          },
                        },
                      }
                    : {'action': 'none', 'next_wake': 18};
              }
              throw StateError(lane);
            },
      );
      addTearDown(s.releaseDshLease);

      // Only the official runner polls. Wait for its committed reply before
      // enqueuing the next turn, including when the server is already awake.
      Future<void> waitForReplies(int count) async {
        final elapsed = Stopwatch()..start();
        while ((await s.receiverDiagnostics('f_mock'))['answered'] != count) {
          if (elapsed.elapsed > const Duration(seconds: 12)) {
            fail('Expected $count answers. $hits ${node.errors} $sent');
          }
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }

      Future<void> control(String route, Map data) async {
        final r = await io.post(
          local('/mock/$route'),
          body: jsonEncode(data),
          headers: {'Content-Type': 'application/json'},
        );
        expect(r.statusCode, 200);
      }

      await s.bind(code);
      final nonce = (await s.current())!['binding'] as String;
      await s.enable(nonce, true);
      await s.setAutonomous(nonce, true);
      final epoch = (await s.current())!['epoch'] as int;
      final lost = await s.acquireDshLease(nonce, epoch, 'active');
      expect(lost, isNotNull);
      await s.dshBackground(nonce, 'active', cancelled: lost!);
      await waitForReplies(1);
      expect(hits, containsAllInOrder(['GET turns', 'POST agency']));
      expect(sent, hasLength(1), reason: (await s.decisions(nonce)).toString());
      wake = true;
      await control('agency', {
        'isle': 'wake',
        'reasons': ['wake'],
      });
      await waitForReplies(2);
      await control('visit', {'lines': 1});
      await waitForReplies(3);
      expect(node.errors, isEmpty);
      await s.releaseDshLease();
      expect(sent, hasLength(3));
      // Mock town records its verdict on a different thread after the ACK.
      final reportWait = Stopwatch()..start();
      late Map state;
      while (true) {
        state = jsonDecode((await io.get(local('/mock/report'))).body);
        if ((state['visits'] as List).isNotEmpty &&
            (state['decisions'] as List).length >= 2) {
          break;
        }
        if (reportWait.elapsed > const Duration(seconds: 3)) {
          fail('Missing visit or agency outcome after three replies.');
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(state['visits'], hasLength(1));
      expect(state['decisions'], hasLength(2));
      // Initial App load only. This wake does not supply a map digest.
      expect(hits.where((h) => h == 'GET static'), hasLength(1));
      expect(hits.where((h) => h == 'POST agency'), hasLength(1));
      expect(state['open'], 0, reason: (await s.decisions(nonce)).toString());
      expect(state['decisions'][0]['next_wake'], 18);
      expect(
        state['decisions'][1]['raw']['wake']['plan']['stops'][0]['go'],
        'B-0176',
      );
      expect(state['visits'][0]['answered'], 1);
      expect(state['visits'][0]['acts'][0]['kind'], 'promise');
      expect(state['activity_ok'], true);
      expect(state['jingyu_ok'], true);
      // Validate the official advertised turn kinds, not purchase permission.
      expect(state['build_ok'], true);
      expect((await s.receiverDiagnostics('f_mock'))['answered'], 3);
    },
  );
}
