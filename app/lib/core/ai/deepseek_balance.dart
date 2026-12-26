import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../database/app_database.dart';
import '../diagnostics/daily_balance_spend.dart';
import '../storage/secure_config.dart';

class DeepSeekBalance {
  DeepSeekBalance._();

  static Timer? _midnightTimer;
  static Timer? _catchUpTimer;
  static bool _sampling = false;
  // Only automatic catch-up waits. Never retain the key or carry an
  // authentication failure across accounts, app restarts or a clock rollback.
  static ({String account, DateTime at})? _rejected;
  static const _authRetry = Duration(hours: 1);
  static final _balanceUri = Uri.https('api.deepseek.com', '/user/balance');

  // A relay key belongs to the relay even if its model is named DeepSeek.
  // Null distinguishes an unsupported origin from an unconfigured key.
  static Future<String?> _officialKey() async {
    final profile = await SecureConfig.instance.readFirstProfile();
    final uri = Uri.tryParse(profile.endpoint);
    if (uri == null || uri.scheme != _balanceUri.scheme ||
        uri.host != _balanceUri.host || uri.port != _balanceUri.port ||
        uri.userInfo.isNotEmpty) return null;
    return profile.apiKey.trim();
  }

  /// Both runtimes install this. Work fences protect restore/transfer, while
  /// observation ordering makes overlapping successful reads harmless.
  /// Installed only after startup recovery. The first catch-up tick is a minute
  /// later, and each tick checks the recovery/active-brain fence again.
  static void installDailySampling(AppDatabase db) {
    _midnightTimer?.cancel();
    _catchUpTimer?.cancel();
    void scheduleMidnight() {
      final now = DateTime.now();
      final next = DateTime(now.year, now.month, now.day + 1);
      _midnightTimer = Timer(next.difference(now), () {
        unawaited(sampleMissingDay(db));
        scheduleMidnight();
      });
    }
    scheduleMidnight();
    // Also catches process resume and local clock/date changes. A current-day
    // baseline avoids extra network calls on ordinary ticks.
    _catchUpTimer = Timer.periodic(const Duration(minutes: 1),
      (_) => unawaited(sampleMissingDay(db)));
  }

  static Future<void> sampleMissingDay(AppDatabase db, {
    http.Client Function()? clientFactory,
    Future<String?> Function()? keyReader,
    DateTime Function()? clock,
  }) async {
    if (_sampling) return;
    _sampling = true;
    try {
      if (!await db.brainWorkAllowed()) return;
      final key = (await (keyReader ?? _officialKey)())?.trim();
      if (key == null || key.isEmpty) return;
      final now = (clock ?? DateTime.now)();
      final account = DailyBalanceSpend.account(key);
      final rejected = _rejected;
      if (rejected != null && rejected.account == account &&
          !now.isBefore(rejected.at) && now.difference(rejected.at) < _authRetry) return;
      if (await DailyBalanceSpend.hasBaseline(db, account, now: now)) return;
      await display(db: db, clientFactory: clientFactory, keyReader: keyReader, clock: clock);
    } catch (_) {
      // An unavailable sample is never treated as a zero balance.
    } finally { _sampling = false; }
  }

  static Future<String> display({AppDatabase? db,
    http.Client Function()? clientFactory,
    Future<String?> Function()? keyReader,
    DateTime Function()? clock,
    void Function(String account, Map<String,int> balances, DateTime observed)? onSample,
  }) async {
    final readKey = keyReader ?? _officialKey;
    final now = clock ?? DateTime.now;
    final String key;
    try {
      final value = await readKey();
      if (keyReader == null && value == null) return 'DeepSeek 余额：仅支持官方接口';
      key = (value ?? '').trim();
    } catch (_) {
      return 'DeepSeek 余额：暂时无法读取配置';
    }
    if (key.isEmpty) return 'DeepSeek 余额：未配置 Key';
    final database = db ?? AppDatabase.instance;
    final client = clientFactory?.call() ?? http.Client();
    try {
      final fence = await database.captureBrainWorkFence();
      final requestedAt = now();
      final request = http.Request('GET', _balanceUri)
        ..followRedirects = false
        ..headers['Authorization'] = 'Bearer $key';
      final response = await client.send(request).then(http.Response.fromStream)
          .timeout(const Duration(seconds: 8));
      if (response.statusCode == 401 || response.statusCode == 403) {
        _rejected = (account: DailyBalanceSpend.account(key), at: now());
      }
      if (response.statusCode != 200) return 'DeepSeek 余额：查询失败（HTTP ${response.statusCode}）';
      if (_rejected?.account == DailyBalanceSpend.account(key)) _rejected = null;
      final decoded = jsonDecode(response.body);
      if (decoded is! Map || decoded['balance_infos'] is! List) {
        return 'DeepSeek 余额：返回格式不支持';
      }
      final amounts = <String>[];
      final balances = <String, int>{};
      for (final item in decoded['balance_infos'] as List) {
        if (item is! Map) continue;
        final currency = item['currency']?.toString() ?? '';
        final amount = DailyBalanceSpend.parseAmount(item['total_balance']);
        if (amount != null && (currency == 'CNY' || currency == 'USD')) {
          amounts.add('${currency == 'CNY' ? '¥' : '\$'}${(amount / DailyBalanceSpend.scale).toStringAsFixed(2)}');
          balances[currency] = amount;
        }
      }
      if ((await readKey() ?? '').trim() != key) {
        return 'DeepSeek 余额：接口或 Key 已切换，请重新查询';
      }
      if (balances.isNotEmpty && fence != null) {
        await DailyBalanceSpend.record(database, accountId: DailyBalanceSpend.account(key),
          balances: balances, requestedAt: requestedAt, observedAt: now(), fence: fence);
      }
      if (balances.isNotEmpty) onSample?.call(DailyBalanceSpend.account(key), balances, now());
      return amounts.isEmpty ? 'DeepSeek 余额：无可显示金额'
          : 'DeepSeek 余额：${amounts.join(' / ')}';
    } catch (_) {
      return 'DeepSeek 余额：暂时无法查询';
    } finally {
      client.close();
    }
  }
}
