import 'dart:convert';

import 'package:uuid/uuid.dart';

import '../storage/secure_config.dart';
import 'island_client.dart';
import 'island_store.dart';
import 'island_model.dart';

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
    final missing = <String>[];
    Future<Map<String, dynamic>?> section(IslandRead read, String label) async {
      try {
        final data = await client.read(read, token);
        if (data['fish_id'] != null && data['fish_id'] != b['id'])
          throw const IslandError('鱼号不一致');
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
    ]);
    status['socialCap'] = islandAmount(sections[3]?['今天的社交预算']);
    status['socialLeft'] = islandAmount(sections[3]?['今天还能花']);
    status['isleInfo'] = islandText(sections[4]?['text'], 1600);
    final rawRows = sections[0]?['receipts'];
    final spending = sections[1];
    final ties = sections[2]?['ties'];
    if (rawRows is! List && !missing.contains('回执')) missing.add('回执');
    final amount = islandAmount(spending?['today']);
    if (amount.isNotEmpty) status['spent'] = amount;
    status['promises'] = [
      if (ties is List)
        for (final t
            in ties
                .whereType<Map>()
                .where((t) => t['kind'] == 'promise')
                .take(12))
          {
            'who': islandText(t['who_name'], 60),
            'what': islandText(t['what'], 100),
            'due': islandEpoch(t['due']),
            'when': islandText(t['when_zh'], 40),
          },
    ];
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
