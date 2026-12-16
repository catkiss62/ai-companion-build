/// The compact report deliberately has its own allow-list. Do not forward
/// unstructured notes, request payloads or newly added diagnostic fields.
Future<Map<String, Object>> islandCheckSummary(
  Future<Map<String, Object?>> Function() load,
) async {
  try {
    final data = await load().timeout(const Duration(seconds: 3));
    if (data['bound'] != true) return {'bound': false};
    final rows = data['decisions'];
    final trips = data['trips'];
    return {
      'bound': true,
      if (trips is List)
        'trips': [
          for (final trip in trips.whereType<Map>().take(10)) _trip(trip),
        ],
      'recent': [
        if (rows is List)
          for (final row in rows.whereType<Map>().take(30)) _entry(row),
      ],
    };
  } catch (_) {
    // An unavailable island database must not prevent a regular export.
    return {'available': false};
  }
}

Map<String, Object> _trip(Map row) {
  const values = {
    'path': {'direct', 'agency'},
    'phase': {
      'dsh_pending',
      'dsh_started',
      'submitting',
      'walking',
      'uncertain',
      'closed',
      'unknown',
    },
    'outcome': {
      'arrived',
      'negative',
      'departed',
      'accepted',
      'closed',
      'unconfirmed',
      'rerouted',
      'expired_unverified',
    },
    'report': {'none', 'pending', 'sent', 'failed'},
  };
  return {
    if (row['at'] is int) 'at': row['at'] as int,
    for (final key in const ['timed', 'turn', 'receipt', 'expired'])
      if (row[key] is bool) key: row[key] as bool,
    for (final e in values.entries)
      if (e.value.contains(row[e.key])) e.key: row[e.key] as String,
  };
}

Map<String, Object> _entry(Map row) {
  const kinds = {
    'plan',
    'agency',
    'wake',
    'turn',
    'visit',
    'game',
    'social',
    'photo',
    'sync',
    'intent',
    'drive',
    'travel',
    'walk',
    'rules',
    'skip',
  };
  final kind = kinds.contains(row['kind']) ? row['kind'] as String : 'other';
  final reason = row['reason'];
  final result = switch (row['state']) {
    '插件已保存' => 'plugin_saved',
    '插件暂停' => 'plugin_hold',
    '本机未执行' || '本机限制' || '已拦截' => 'app_blocked',
    '未提交' || '未发出' || '未执行' => 'not_submitted',
    '岛服拒绝' || '未办成' => 'server_refused',
    '主动略过' => 'agent_skipped',
    '已取消' || '已撤回' => 'cancelled',
    '已改道' => 'rerouted',
    '已结束·未核实' => 'ended_unverified',
    '已退款' => 'refunded',
    '待核对' || '待核实' || '处理中断' || '超时' => 'unconfirmed',
    '待确认' => 'needs_confirmation',
    '部分提交' || '部分完成' => 'partial',
    '已完成' || '已到达' || '已发送' || '已读' || '已确认' => 'completed',
    _ when kind == 'skip' => 'agent_skipped',
    '已交回合' ||
    '已提交' ||
    '已申请' ||
    '已出发' ||
    '已受理' ||
    '进行中' ||
    '在路上' ||
    '待处理' ||
    '处理中' => 'in_progress',
    _ => 'unknown',
  };
  return {
    if (row['at'] is int) 'at': row['at'] as int,
    'kind': kind,
    'result': result,
    if (result == 'unconfirmed')
      'stage': switch (row['state']) {
        '处理中断' => 'interrupted',
        '超时' => 'timeout',
        '待核对' => 'awaiting_check',
        _ => 'unverified',
      },
    if (reason is String &&
        const {
          'local_P01',
          'local_P02',
          'local_A01',
          'local_A02',
          'local_R01',
          'local_R02',
          'local_B01',
          'local_B02',
          'local_M01',
          'duplicate',
        }.contains(reason))
      'reason': reason,
  };
}
