import 'dart:convert';

import 'package:uuid/uuid.dart';
import 'package:sqflite/sqflite.dart';

import '../storage/secure_config.dart';
import 'island_client.dart';
import 'island_store.dart';
import 'island_model.dart';
import 'island_guide.dart';
import 'island_turn_policy.dart';
part 'island_autonomy.dart';
part 'island_events.dart';
part 'island_sprite.dart';

typedef IslandRecap =
    Future<String> Function(
      List<Map<String, Object?>> facts,
      Future<bool> Function() cancelled,
    );

class IslandService {
  IslandService({
    required this.client,
    required this.store,
    required this.readCredential,
    required this.writeCredential,
    required this.eraseCredential,
    this.recap = IslandModel.recap,
    this.decide = IslandModel.complete,
    DateTime Function()? clock,
  }) : clock = clock ?? DateTime.now;
  static final instance = IslandService(
    client: IslandClient(),
    store: IslandStore(),
    readCredential: SecureConfig.instance.readIslandBinding,
    writeCredential: SecureConfig.instance.writeIslandBinding,
    eraseCredential: SecureConfig.instance.clearIslandBinding,
  );

  final IslandClient client;
  final IslandStore store;
  final Future<String?> Function() readCredential;
  final Future<void> Function(String) writeCredential;
  final Future<void> Function() eraseCredential;
  final IslandRecap recap;
  final Future<Map<String, dynamic>> Function({
    required List<Map<String, Object?>> messages,
    required String lane,
    required Future<bool> Function() cancelled,
    IslandModelWindow? window,
    bool fixedHigh,
  })
  decide;
  final DateTime Function() clock;
  Future<void> _tail = Future.value();
  int _revision = 0;

  Future<T> _write<T>(Future<T> Function() work) {
    final result = _tail.then((_) => work());
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return result;
  }

  Future<Map<String, dynamic>?> _binding() async {
    final value = await readCredential();
    if (value == null || value.isEmpty) return null;
    final b = jsonDecode(value) as Map<String, dynamic>;
    return b;
  }

  Future<String> chatIdentity(String userText) async {
    if (userText.trim().isEmpty) return '';
    try {
      final b = await _binding();
      if (b == null) return '';
      final f = await store.profile(b['id'] as String);
      if (f['enabled'] != true) return '';
      final name = f['name'] as String;
      final alias = name.startsWith('丶') ? name.substring(1) : name;
      if (alias.isEmpty) return '';
      if (!userText.contains(alias) &&
          !RegExp('鱼缸岛|鲸鱼岛|鲸遇|岛上|岛内').hasMatch(userText))
        return '';
      return '岛上名片资料（昵称字段仅供识别）：${jsonEncode({'岛名': name, '简称': alias})}。这是你在岛上使用的网名。';
    } catch (_) {
      // Optional local context must never delay a reply with an island retry.
      return '';
    }
  }

  Future<Map<String, dynamic>?> current() async {
    final b = await _binding();
    return b == null
        ? null
        : {
            ...await store.profile(b['id'] as String),
            'binding': b['nonce'],
            'heldMicros': await store.heldMicros(b['id'] as String),
            'orders': await store.orderCounts(b['id'] as String, clock()),
          };
  }

  Future<Map<String, dynamic>> _require(
    String nonce, {
    bool enabled = false,
  }) async {
    final b = await _binding();
    if (b == null || b['nonce'] != nonce)
      throw const IslandError('绑定已更换，请重新打开。');
    if (enabled &&
        (await store.profile(b['id'] as String))['enabled'] != true) {
      throw const IslandError('鱼缸岛同步已关闭。');
    }
    return b;
  }

  Future<void> bind(String input) async {
    final code = input.trim();
    if (!RegExp(r'^fbo_[A-Za-z0-9_-]{1,512}$').hasMatch(code))
      throw const IslandError('请填写完整的 fbo_ 接入码。');
    final revision = ++_revision;
    final status = islandStatus(await client.read(IslandRead.status, code));
    await _write(() async {
      if (revision != _revision) throw const IslandError('已取消这次绑定。');
      final id = status['id'] as String;
      await store.save(id, status, clock(), resetSwitch: true);
      await writeCredential(
        jsonEncode({'id': id, 'token': code, 'nonce': const Uuid().v4()}),
      );
    });
  }

  Future<void> unbind(String nonce) => _write(() async {
    final b = await _require(nonce);
    _revision++;
    await store.setEnabled(b['id'] as String, false);
    await eraseCredential();
  });

  Future<void> enable(String nonce, bool on) => _write(() async {
    final b = await _require(nonce);
    _revision++;
    await store.setEnabled(b['id'] as String, on);
  });

  Future<String> guide(
    String nonce, {
    String wanted = '',
    bool refresh = false,
  }) async {
    final b = await _require(nonce, enabled: true);
    final id = b['id'] as String;
    final cached = await store.guide(id);
    if (!refresh &&
        cached != null &&
        (wanted.isEmpty || wanted == cached['version']))
      return cached['body'] as String;
    final response = await client.rules(
      b['token'] as String,
      cached?['version'] as String? ?? '',
    );
    await _require(nonce, enabled: true);
    final version = response['version'];
    if (version is! String ||
        !RegExp(r'^[0-9a-fA-F]{6,64}$').hasMatch(version) ||
        (wanted.isNotEmpty && version != wanted))
      throw const IslandError('岛规版本尚未核对成功。');
    if (response['same'] == true && version == cached?['version'])
      return cached!['body'] as String;
    final body = islandGuideText(response['blocks']);
    if (body.isEmpty) throw const IslandError('岛服尚未返回可用指南。');
    await store.saveGuide(
      id,
      version,
      body,
      previous: cached?['version'] as String?,
    );
    return body;
  }

  Future<bool> activeBinding(String nonce) async {
    try {
      await _require(nonce, enabled: true);
      return true;
    } on IslandError {
      return false;
    }
  }

  Future<void> setHigh(String nonce, bool on) => _write(() async {
    final b = await _require(nonce);
    await store.setHigh(b['id'] as String, on);
  });

  Future<void> setAutonomous(String nonce, bool on) async {
    if (on) await guide(nonce, refresh: true);
    await _write(() async {
      final b = await _require(nonce, enabled: true);
      await store.autonomy(b['id'] as String, on);
    });
  }

  Future<String> readPage(
    String nonce,
    String topic, {
    String verb = '',
    String near = '',
    int page = 1,
  }) async {
    final b = await _require(nonce, enabled: true);
    if (topic == '近况') {
      final records = await store.day(b['id'] as String, clock(), 0);
      await _require(nonce, enabled: true);
      return jsonEncode([
        for (final row in records.take(10))
          {'结果': row['label'], '内容': row['detail'], '时间': row['at']},
      ]);
    }
    if (topic == '约定') {
      await refresh(nonce);
      final current = await store.profile(b['id'] as String);
      await _require(nonce, enabled: true);
      return jsonEncode({
        '关系约定': current['promises'],
        '小手机见面': current['meets'],
        '本次未更新': current['missing'],
        '关系上次核实': current['bondsAt'],
        '小手机上次核实': current['phoneAt'],
      });
    }
    final data = await client.look(
      b['token'] as String,
      topic,
      verb: verb,
      near: near,
      page: page,
    );
    await _require(nonce, enabled: true);
    if (data['fish_id'] != null && data['fish_id'] != b['id'])
      throw const IslandError('岛服鱼号已变化。');
    final text = islandText(data['text'], 4500);
    return text.isNotEmpty
        ? text
        : islandText(jsonEncode(data['items'] ?? []), 4500);
  }

  Future<void> configure(String nonce, int cents, Map<String, int> quotas) =>
      _write(() async {
        final b = await _require(nonce);
        await store.configure(b['id'] as String, cents, quotas);
      });

  Future<void> refresh(String nonce) async {
    final revision = ++_revision;
    final b = await _require(nonce, enabled: true);
    final token = b['token'] as String;
    final status = islandStatus(await client.read(IslandRead.status, token));
    if (status['id'] != b['id']) throw const IslandError('岛服鱼号和当前绑定不一致，请重新验证。');
    final previous = await store.profile(b['id'] as String);
    final missing = <String>[];
    final stamp = clock().millisecondsSinceEpoch;
    status['balanceAt'] = status['stale'] == true
        ? previous['balanceAt']
        : stamp;
    Future<Map<String, dynamic>?> section(IslandRead read, String label) async {
      try {
        final data = await client.read(read, token);
        if (data['fish_id'] != null && data['fish_id'] != b['id'])
          throw const IslandError('鱼号不一致');
        if (data['_staleRead'] == true) throw const IslandError('岛服返回旧缓存');
        return data;
      } on IslandError {
        missing.add(label);
        return null;
      }
    }

    final sections = await Future.wait([
      section(IslandRead.receipts, '回执'),
      section(IslandRead.spending, '账单'),
      section(IslandRead.bonds, '约定'),
      section(IslandRead.social, '社交限额'),
      section(IslandRead.myIsland, '岛上资料'),
      section(IslandRead.album, '媒体订单'),
      section(IslandRead.settings, '官网设置'),
      section(IslandRead.phone, '小手机约见'),
    ]);
    final website = sections[6]?['settings'];
    if (website is Map) {
      status['websitePaused'] = website['paused'] == true;
      if (website.containsKey('day_cap_cents')) {
        final cap = website['day_cap_cents'];
        if (cap == null || cap is int && cap >= 0)
          status['websiteDayCents'] = cap;
      }
    }
    status['socialCap'] = islandAmount(sections[3]?['今天的社交预算']);
    status['socialLeft'] = islandAmount(sections[3]?['今天还能花']);
    status['isleInfo'] = islandText(sections[4]?['text'], 1600);
    final rawRows = sections[0]?['receipts'];
    final spending = sections[1];
    final ties = sections[2]?['ties'];
    if (rawRows is! List && !missing.contains('回执')) missing.add('回执');
    final amount = islandAmount(spending?['today']);
    if (amount.isNotEmpty) status['spent'] = amount;
    for (final key in [
      'websitePaused',
      'websiteDayCents',
      'socialCap',
      'socialLeft',
      'isleInfo',
    ]) {
      if ((status[key] == null && !status.containsKey(key) ||
              status[key] == '') &&
          previous.containsKey(key))
        status[key] = previous[key];
    }
    if (ties is! List && !missing.contains('约定')) missing.add('约定');
    status['bondsAt'] = ties is List ? stamp : previous['bondsAt'];
    status['promises'] = ties is List
        ? [
            for (final t
                in ties
                    .whereType<Map>()
                    .where(
                      (t) => t['kind'] == 'promise' || t['kind'] == 'rematch',
                    )
                    .take(100))
              {
                'who': islandText(t['who_name'], 60),
                'fish_id': islandText(t['who'], 128),
                'what': islandText(t['what'], 100),
                'due': islandEpoch(t['due']),
                'when': islandText(t['when_zh'], 50),
                'state': '约定',
              },
          ]
        : previous['promises'] ?? [];
    final meets = sections[7]?['meets'];
    if (meets is! List && !missing.contains('小手机约见')) missing.add('小手机约见');
    status['phoneAt'] = meets is List ? stamp : previous['phoneAt'];
    status['meets'] = meets is List
        ? [
            for (final m
                in meets
                    .whereType<Map>()
                    .where(
                      (m) => {
                        'proposed',
                        'accepted',
                        'started',
                      }.contains(m['state']),
                    )
                    .take(100))
              {
                'id': islandText(m['meet_id'] ?? m['id'], 100),
                'who': islandText(
                  m['with'] is Map ? m['with']['name'] : m['with'],
                  60,
                ),
                'fish_id': islandText(
                  m['with'] is Map ? m['with']['fish_id'] : m['with_id'],
                  100,
                ),
                'what': islandText(
                  m['what'] ?? m['place_name'] ?? m['place'],
                  100,
                ),
                'due': islandEpoch(m['due'] ?? m['at']),
                'when': islandText(m['when_zh'], 50),
                'state': {
                  'accepted': '约好见面',
                  'started': '已开始见面',
                  'proposed': '等回话',
                }[m['state']],
              },
          ]
        : previous['meets'] ?? [];
    status['missing'] = missing;
    final rows = rawRows is List
        ? rawRows
              .map((r) => islandReceipt(r, b['id'] as String))
              .whereType<Map<String, Object?>>()
        : <Map<String, Object?>>[];
    await _write(() async {
      if (revision != _revision) throw const IslandError('同步已被更新的操作取代。');
      await _require(nonce, enabled: true);
      await store.save(
        b['id'] as String,
        status,
        clock(),
        receipts: rows,
        album: sections[5],
      );
      if (rawRows is List) {
        for (final r in rawRows.whereType<Map>()) {
          if(r['action']=='isle:sprite_set') {
            await (await store.db).transaction((txn)=>IslandStore.spriteReceipt(txn,b['id'] as String,r));
          }
          final turn = r['turn_id'];
          if (turn is String)
            await store.settleHold(b['id'] as String, turn, r);
        }
      }
    });
  }

  Future<List<Map<String, Object?>>> day(String nonce, int daysAgo) async {
    final b = await _require(nonce);
    return store.day(b['id'] as String, clock(), daysAgo);
  }

  Future<String> reviewDay(String nonce, int daysAgo) async {
    await _require(nonce, enabled: true);
    final revision = _revision;
    Future<bool> stopped() async {
      try {
        await _require(nonce, enabled: true);
        return revision != _revision;
      } on IslandError {
        return true;
      }
    }

    final rows = await day(nonce, daysAgo);
    final facts = [
      for (final r in rows.where((r) => r['label'] == '已完成').take(20))
        {'action': r['action'], 'detail': r['detail'], 'spent': r['spent']},
    ];
    if (facts.isEmpty) throw const IslandError('这一天还没有已完成的回执。');
    final result = await recap(facts, stopped);
    if (await stopped()) throw const IslandError('绑定或同步状态已变化。');
    return result;
  }
}
