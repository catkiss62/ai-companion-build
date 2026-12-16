import 'dart:convert';
import 'package:ai_companion_localfirst/core/sync/island_check_summary.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'compact island report contains only time, status and stable categories',
    () async {
      const secret = 'private_nickname_credential';
      final out = await islandCheckSummary(
        () async => {
          'bound': true,
          'receiver': secret,
          'trips': [
            {
              'path': 'direct',
              'phase': 'walking',
              'outcome': 'unconfirmed',
              'report': 'pending',
              'receipt': true,
              'target': secret,
            },
            for (var i = 0; i < 12; i++)
              {
                'path': secret,
                'phase': secret,
                'receipt': secret,
                'report': secret,
                'at': secret,
              },
          ],
          'decisions': [
            for (final state in [
              '主动略过',
              '本机未执行',
              '岛服拒绝',
              '已受理',
              '已完成',
              '插件已保存',
              '插件暂停',
              '待核对',
              '未提交',
            ])
              {
                'kind': 'social',
                'title': secret,
                'at': 123,
                'state': state,
                'detail': secret,
                'reason': state == '本机未执行' ? 'local_M01' : secret,
                'payload': {'text': secret},
              },
            for (var i = 0; i < 50; i++)
              {'state': secret, 'at': secret, 'kind': secret},
          ],
        },
      );
      final recent = (out['recent'] as List).cast<Map>();
      expect(recent, hasLength(30));
      expect(out['trips'], hasLength(10));
      expect((out['trips'] as List).first, {
        'path': 'direct',
        'phase': 'walking',
        'outcome': 'unconfirmed',
        'report': 'pending',
        'receipt': true,
      });
      expect(recent[7]['stage'], 'awaiting_check');
      expect(recent.take(9).map((r) => r['result']), [
        'agent_skipped',
        'app_blocked',
        'server_refused',
        'in_progress',
        'completed',
        'plugin_saved',
        'plugin_hold',
        'unconfirmed',
        'not_submitted',
      ]);
      expect(recent[1]['reason'], 'local_M01');
      expect(jsonEncode(out), isNot(contains(secret)));
    },
  );
  test(
    'rerouting and expired history are distinct from a verified arrival',
    () async {
      final out = await islandCheckSummary(() async => {
        'bound': true,
        'decisions': [
          for (final state in ['已改道', '已结束·未核实', '已到达'])
            {'kind': 'travel', 'state': state, 'detail': 'private_destination'},
        ],
      });
      expect((out['recent'] as List).cast<Map>().map((r) => r['result']),
          ['rerouted', 'ended_unverified', 'completed']);
      expect(jsonEncode(out), isNot(contains('private_destination')));
    },
  );
  test(
    'absent and unavailable are different and never expose raw errors',
    () async {
      expect(await islandCheckSummary(() async => {'bound': false}), {
        'bound': false,
      });
      expect(await islandCheckSummary(() async => throw Exception('private')), {
        'available': false,
      });
    },
  );
}
