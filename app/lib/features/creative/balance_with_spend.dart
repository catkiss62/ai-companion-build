import 'dart:async';
import 'package:flutter/material.dart';
import '../../core/ai/first_channel_route.dart';
import '../../core/ai/m_plan_quota.dart';
import '../../core/database/app_database.dart';
import '../../core/diagnostics/daily_balance_spend.dart';
import '../../core/storage/secure_config.dart';

class BalanceWithSpend extends StatefulWidget {
  const BalanceWithSpend({super.key, required this.balance, this.database, this.secure, this.readQuota});
  final Future<String> balance;
  final AppDatabase? database;
  final SecureConfig? secure;
  final Future<MPlanQuota?> Function(String key)? readQuota;

  @override
  State<BalanceWithSpend> createState() => _BalanceWithSpendState();
}

class _BalanceWithSpendState extends State<BalanceWithSpend> {
  static const _viewKey = 'sidebar_balance_view_v1';
  // Both sidebar layouts can be closed and reopened while a tap is saving.
  // Serialize just these writes, without retaining a widget or an account.
  static final _pendingWrites = Expando<Future<void>>();
  AppDatabase get _db => widget.database ?? AppDatabase.instance;
  String label = '今日：读取中…';
  String detail = '正在读取账户余额记录';
  String? recordedBalance;
  Timer? timer;
  int _loadRevision = 0, _planRevision = 0;
  String? _fingerprint;
  bool? _preferPlan;
  bool get _showPlan => _preferPlan == true && _fingerprint != null;
  String _planText = 'M Plan 查询中…';

  SecureConfig get _secure => widget.secure ?? SecureConfig.instance;
  @override
  void initState() {
    super.initState();
    _update();
    timer = Timer.periodic(const Duration(seconds: 10), (_) => _update());
  }

  void _update() {
    unawaited(_loadBalance());
    unawaited(_loadPlan());
  }

  static Future<bool> _readPreference(AppDatabase db) async {
    try {
      await _pendingWrites[db];
      return await db.getSetting(_viewKey) == 'm_plan';
    } catch (_) {
      return false;
    }
  }

  static Future<void> _writePreference(AppDatabase db, bool plan) async {
    try {
      await _pendingWrites[db];
      await db.setSetting(_viewKey, plan ? 'm_plan' : 'deepseek');
    } catch (_) {
      // The current view remains usable even if local storage is unavailable.
    }
  }

  Future<void> _loadBalance() async {
    final revision = ++_loadRevision;
    final secure = _secure;
    try {
      // display() persists its successful reading before resolving this future.
      await widget.balance;
      if (!mounted || revision != _loadRevision) return;
      final key = (await secure.readDeepSeekApiKey() ?? '').trim();
      final value = await DailyBalanceSpend.today(_db,
        DailyBalanceSpend.account(key));
      final currentKey = (await secure.readDeepSeekApiKey() ?? '').trim();
      if (!mounted || revision != _loadRevision || currentKey != key) return;
      setState(() {
        label = value.label; detail = value.detail; recordedBalance = value.balanceLabel;
      });
    } catch (_) {
      if (mounted && revision == _loadRevision) setState(() {
        label = '今日：待记录'; detail = '暂时无法读取账户余额记录，请稍后重试。';
        recordedBalance = null;
      });
    }
  }

  String _describe(MPlanQuota? quota) {
    if (quota == null || !quota.fresh) return 'M Plan 周额度暂时无法查询';
    if (quota.unlimited) return 'M Plan 无周额度限制';
    final value = quota.remainingPercent;
    if (value == null) return 'M Plan 周额度暂时无法查询';
    final percent = !quota.exhausted && value < 1 ? '<1'
        : value.toStringAsFixed(value == value.round() ? 0 : 1);
    String two(int n) => n.toString().padLeft(2, '0');
    final at = quota.resetsAt?.toLocal();
    final reset = at == null ? '' : ' · ${at.month}/${at.day} ${two(at.hour)}:${two(at.minute)} 重置';
    return 'M Plan 周剩余 $percent%$reset';
  }

  Future<void> _loadPlan() async {
    final revision = ++_planRevision;
    final secure = _secure;
    final preference = _preferPlan ?? await _readPreference(_db);
    if (!mounted || revision != _planRevision) return;
    final plan = await FirstChannelPlan.read(secure);
    if (!mounted || revision != _planRevision) return;
    final hash = plan.active ? plan.fingerprint : null;
    if (hash != _fingerprint || _preferPlan == null) {
      setState(() {
        _preferPlan = preference;
        _fingerprint = hash;
        _planText = 'M Plan 查询中…';
      });
    }
    if (!_showPlan || hash == null) return;
    MPlanQuota? quota;
    try {
      quota = await (widget.readQuota?.call(plan.apiKey) ?? MPlanQuota.read(plan.apiKey));
    } catch (_) { /* Display unknown; never turn an error into zero. */ }
    final current = await FirstChannelPlan.read(secure);
    if (!mounted || revision != _planRevision || !_showPlan) return;
    if (current.fingerprint != hash) {
      // Never show a late result for a replaced account.
      setState(() {
        _fingerprint = current.active ? current.fingerprint : null;
        _planText = 'M Plan 查询中…';
      });
      unawaited(_loadPlan());
      return;
    }
    setState(() => _planText = _describe(quota));
  }

  void _switchAccountView() {
    final plan = !_showPlan;
    setState(() {
      _preferPlan = plan;
      _planText = 'M Plan 查询中…';
    });
    _pendingWrites[_db] = _writePreference(_db, plan);
    unawaited(_loadPlan());
  }

  @override
  void didUpdateWidget(covariant BalanceWithSpend oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.balance, widget.balance) || oldWidget.secure != widget.secure ||
        oldWidget.database != widget.database) {
      recordedBalance = null;
      if (oldWidget.database != widget.database || oldWidget.secure != widget.secure) {
        _preferPlan = null;
        _fingerprint = null;
      }
      _update();
    }
  }
  @override
  void dispose() { timer?.cancel(); super.dispose(); }

  @override
  Widget build(BuildContext context) => FutureBuilder<String>(future: widget.balance,
    builder: (_, snapshot) {
      if (_preferPlan == null) return const Text('查询中…');
      final official = snapshot.data != null &&
          (snapshot.data!.startsWith('DeepSeek 余额：¥') || snapshot.data!.startsWith('DeepSeek 余额：\$'))
          ? recordedBalance ?? snapshot.data! : snapshot.data ?? 'DeepSeek 余额：查询中…';
      return Wrap(spacing: 12, runSpacing: 4, children: [
        if (_fingerprint == null) Text(official)
        else Semantics(button: true, hint: _showPlan ? '切换到 DeepSeek 余额' : '切换到 M Plan 周额度',
          child: InkWell(onTap: _switchAccountView, child: Text(_showPlan ? _planText : official))),
        if (!_showPlan)
          InkWell(onTap: () => showDialog<void>(context: context, builder: (c) => AlertDialog(
            title: const Text('今日消耗'), content: SingleChildScrollView(child: Text(
              _fingerprint == null ? detail : '仅统计 DeepSeek 官方余额变化，M Plan 的周额度和积分另计。\n\n$detail')),
            actions: [TextButton(onPressed: () => Navigator.pop(c), child: const Text('知道了'))])), child: Text(label)),
      ]);
    });
}
