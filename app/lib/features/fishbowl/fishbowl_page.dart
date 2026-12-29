import 'dart:async';

import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/fishbowl/island_client.dart';
import '../../core/fishbowl/island_service.dart';
import '../../core/fishbowl/island_store.dart';

import '../../core/fishbowl/island_guide.dart';
import '../../core/presentation/twilight_harbor.dart';
import '../../core/fishbowl/island_calendar.dart';
import 'island_calendar_page.dart';
import 'island_conversations_page.dart';
import 'island_songs.dart';
import 'island_photos.dart';

part 'island_activity.dart';
part 'island_session_card.dart';
part 'island_decisions.dart';
part 'island_order_review.dart';

class FishbowlPage extends StatefulWidget {
  const FishbowlPage({super.key, this.settings = false, this.service});
  final bool settings;
  final IslandService? service;
  @override
  State<FishbowlPage> createState() => _FishbowlPageState();
}

class _FishbowlPageState extends State<FishbowlPage> with WidgetsBindingObserver {
  IslandService get service => widget.service ?? IslandService.instance;
  late bool settings = widget.settings;
  Map<String, dynamic>? fish;
  List<Map<String, Object?>> rows = [];
  String? message;
  String? _confirmedBinding;
  String? summary;
  bool busy = false;
  bool _readingGameRecord = false;
  bool showingDecisions = false;
  int _localRevision = 0;
  int? _readingRevision;
  Timer? _watch;
  Timer? _midnight;
  Timer? _promiseExpiry;
  DateTime? _lastRefresh;
  List<Map<String, Object?>>? decisions;
  String? decisionError;
  Map<String, Object?> receiver = const {};
  int daysAgo = 0;
  String get nonce => fish!['binding'] as String;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _run(() async {
      await _load();
      if (mounted && !settings && fish?['enabled'] == true) await _refresh();
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _watch?.cancel();
    _midnight?.cancel();
    _promiseExpiry?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _watchDecisions();
      _resumeWallet();
    } else {
      _stopWatching();
    }
  }

  void _stopWatching() {
    _midnight?.cancel();
    _promiseExpiry?.cancel();
    _watch?.cancel();
    _watch = null;
    _localRevision++;
  }

  void _watchDecisions() {
    _stopWatching();
    if (settings || fish == null) return;
    final state = WidgetsBinding.instance.lifecycleState;
    if (state != null && state != AppLifecycleState.resumed) return;
    if (!showingDecisions) {
      // The daily allowance changes at midnight, six hours before the
      // itinerary. A local reload also resets the allowance when offline.
      final bj = _beijingNow();
      final next = DateTime.utc(bj.year, bj.month, bj.day + 1);
      _midnight = Timer(next.difference(bj), () => _resumeWallet(newDay: true));
      // Reread the local snapshot at the next cutoff. No town request, and
      // no change to the server's meeting status or the balance refresh.
      final hideAt = fish?['promiseHideAt'];
      if (hideAt is int) {
        final wait = hideAt - service.clock().millisecondsSinceEpoch;
        _promiseExpiry = Timer(Duration(milliseconds: wait), () {
          if (mounted && !settings && !showingDecisions) _reloadReceipts();
        });
      }
      if (fish?['enabled'] == true && daysAgo == 0 && _tripPending) {
        _watch = Timer.periodic(
          const Duration(seconds: 12),
          (_) => _readTripUpdates(),
        );
      }
      return;
    }
    unawaited(_readDecisions());
    if (fish?['enabled'] == true) {
      _watch = Timer.periodic(const Duration(seconds: 5), (_) => _readDecisions());
    }
  }

  DateTime _beijingNow() => DateTime.now().toUtc().add(const Duration(hours: 8));

  bool get _tripPending => rows.any((row) =>
      IslandTravel.itinerary(row['action']) &&
      const {'待核对', '已受理', '在路上', '进行中', '待处理'}
          .contains(row['stage'] ?? row['label']));

  // The receiver can finish a trip while this page stays visible. Read
  // SQLite only, without promoting the cached balance or clearing errors.
  Future<void> _readTripUpdates() async {
    if (!mounted || busy || settings || showingDecisions || daysAgo != 0 ||
        fish == null || ModalRoute.of(context)?.isCurrent == false) return;
    final revision = _localRevision;
    if (_readingRevision == revision) return;
    _readingRevision = revision;
    final binding = nonce;
    try {
      final next = await service.day(binding, 0);
      if (!mounted || busy || revision != _localRevision ||
          binding != fish?['binding'] || daysAgo != 0) return;
      if (next.length == rows.length &&
          next.indexed.every((item) => mapEquals(item.$2, rows[item.$1]))) return;
      setState(() {
        rows = next;
        summary = null;
      });
      if (!_tripPending) {
        _watch?.cancel();
        _watch = null;
      }
    } catch (_) {
      // Leave the last valid snapshot visible until the next local read.
    } finally {
      if (_readingRevision == revision) _readingRevision = null;
    }
  }

  void _resumeWallet({bool newDay = false}) {
    if (!mounted ||
        settings ||
        showingDecisions ||
        fish == null ||
        busy ||
        ModalRoute.of(context)?.isCurrent == false) {
      return;
    }
    final last = _lastRefresh;
    final now = _beijingNow();
    // "我的" shares a 30/hour limit with owner lookups. Reuse local
    // observations on brief foreground switches and keep decisions offline.
    if (fish?['enabled'] == true &&
        (newDay ||
            last == null ||
            !DateUtils.isSameDay(last, now) ||
            now.difference(last) >= const Duration(minutes: 5))) {
      _run(_refresh);
    } else {
      _reloadReceipts();
    }
  }

  // Local SQLite only. The island can finish a decision while this tab is open.
  // Refreshing this list must never call the model or consume a server turn.
  Future<void> _readDecisions() async {
    if (!mounted ||
        !showingDecisions ||
        settings ||
        fish == null ||
        ModalRoute.of(context)?.isCurrent == false) {
      return;
    }
    final revision = _localRevision;
    if (_readingRevision == revision) return;
    _readingRevision = revision;
    final binding = nonce;
    bool active() => mounted && revision == _localRevision && binding == fish?['binding'];
    try {
      final id = fish?['id'];
      final status = id is String && fish?['enabled'] == true && fish?['autonomous'] == true
          ? await service.receiverDiagnostics(id)
          : const <String, Object?>{};
      final next = (await service.decisions(binding)).take(30).toList();
      if (!active()) return;
      final old = decisions;
      if (decisionError == null &&
          old != null &&
          mapEquals(receiver, status) &&
          old.length == next.length &&
          next.indexed.every((v) => mapEquals(v.$2, old[v.$1]))) {
        return;
      }
      setState(() {
        receiver = status;
        decisions = next;
        decisionError = null;
      });
    } on IslandError catch (e) {
      if (active()) {
        setState(() {
          receiver = const {};
          decisions = null;
          decisionError = e.message;
        });
      }
    } catch (_) {
      if (active()) setState(() => decisionError = '暂时无法更新本机决定记录。');
    } finally {
      if (_readingRevision == revision) _readingRevision = null;
    }
  }

  void _selectTab(bool show) {
    if (show == showingDecisions) return;
    setState(() => showingDecisions = show);
    _watchDecisions();
    if (!show) _reloadReceipts();
  }

  Future<void> _refresh() async {
    final binding = nonce;
    _lastRefresh = _beijingNow();
    _confirmedBinding = null;
    await service.refresh(binding);
    if (mounted) _confirmedBinding = binding;
  }

  void _reloadReceipts() {
    // Re-read local events that came in while the user was reading decisions.
    // This must not clear a previous server failure or imply a fresh position.
    _run(() async {}, localOnly: true);
  }

  Future<void> _load() async {
    final next = await service.current();
    final history = next == null
        ? <Map<String, Object?>>[]
        : await service.day(next['binding'] as String, daysAgo);
    if (!mounted) return;
    setState(() {
      if (fish?['binding'] != next?['binding']) {
        summary = null;
        receiver = const {};
        decisions = null;
        decisionError = null;
        showingDecisions = false;
      }
      fish = next;
      rows = history;
    });
    _watchDecisions();
  }

  Future<void> _run(Future<void> Function() task, {bool localOnly = false}) async {
    if (busy) return;
    setState(() {
      busy = true;
      if (!localOnly) message = null;
    });
    String? error;
    try {
      await task();
    } on IslandError catch (e) {
      error = e.message;
    } catch (_) {
      error = '读取失败，请稍后重试。';
    }
    try {
      if (mounted) await _load();
    } catch (_) {
      error ??= '暂时无法读取本机记录。';
    }
    if (mounted) {
      setState(() {
        busy = false;
        if (!localOnly || error != null) message = error;
      });
    }
  }

  Future<void> _bind() async {
    final input = await showDialog<String>(
      context: context,
      builder: (_) => const _BindingDialog(),
    );
    if (!mounted || input == null) return;
    await _run(() => service.bind(input));
  }

  Future<void> _remove() async {
    final id = nonce;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('解除本机绑定？'),
        content: const Text('本机停止同步。用同一鱼号重新绑定后仍可查看已有行程。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('解绑')),
        ],
      ),
    );
    if (ok == true && mounted) await _run(() => service.unbind(id));
  }

  Future<void> _reviewOrders() async {
    if (busy || fish?['enabled'] != true) return;
    final binding = nonce;
    final api = service;
    await showModalBottomSheet<void>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => IslandOrderReviewSheet(
        readOrders: () => api.pendingMediaOrders(binding),
        recheck: (ref) => api.recheckMediaOrder(binding, ref),
      ),
    );
    if (mounted && fish?['binding'] == binding) _reloadReceipts();
  }

  void _showConversations(bool phone) {
    if (!mounted || settings || busy || fish?['enabled'] != true) return;
    final binding = nonce;
    final api = service;
    Navigator.of(context).push<void>(MaterialPageRoute(
      builder: (_) => IslandConversationsPage(
        title: phone ? '小手机' : '串门记录',
        load: () => phone
            ? api.browseIslandPhone(binding)
            : api.browseIslandVisits(binding),
      ),
    ));
  }

  // This is a one-off read. It must not refresh the wallet, mark a cached
  // itinerary as fresh, or display a previous binding's results after a switch.
  Future<void> _showGameRecord() async {
    final epoch = fish?['epoch'];
    if (busy || _readingGameRecord || fish?['enabled'] != true || epoch is! int) return;
    final binding = nonce;
    final revision = _localRevision;
    final api = service;
    bool matches(Map<String, dynamic>? profile) =>
        profile?['binding'] == binding && profile?['epoch'] == epoch && profile?['enabled'] == true;
    setState(() => _readingGameRecord = true);
    String text;
    try {
      if (!matches(await api.current()) || !mounted || revision != _localRevision) return;
      final record = await api.recentGameRecord(binding);
      if (!matches(await api.current())) return;
      text = record.text;
    } catch (_) {
      text = '暂时无法查询岛上战绩，请稍后再试。';
    } finally {
      if (mounted) setState(() => _readingGameRecord = false);
    }
    if (!mounted || revision != _localRevision || !matches(fish) ||
        ModalRoute.of(context)?.isCurrent != true) return;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('岛上近期战绩'),
        scrollable: true,
        content: SelectableText(text),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('关闭')),
        ],
      ),
    );
  }

  Widget _heldTile(Map<String, dynamic> f) {
    final enabled = f['enabled'] == true;
    final held = f['heldBySource'] as Map<String, int>?;
    const labels = {'gift': '礼物', 'media': '媒体订单', 'sprite': '地图立绘', 'other': '其他'};
    final sources = [
      for (final entry in labels.entries)
        if ((held?[entry.key] ?? 0) > 0) '${entry.value} ¥${_heldAmount(held![entry.key]!)}',
    ].join(' · ');
    final media = held == null || (held['media'] ?? 0) > 0;
    final action = !enabled ? '开启同步后可核对' : media ? '查看订单' : '刷新回执';
    return ListTile(
      leading: const Icon(Icons.receipt_long_outlined),
      title: const Text('待核对扣款'),
      subtitle: Text('已预留 ¥${_heldAmount(f['heldMicros'] as int)} · $action'
          '${sources.isEmpty ? '' : '\n$sources'}'),
      trailing: enabled ? const Icon(Icons.chevron_right) : null,
      onTap: busy || !enabled ? null : media ? _reviewOrders : () => _run(_refresh),
    );
  }

  Future<void> _limits() async {
    final id = nonce;
    final result = await showDialog<(int, Map<String, int>)>(
      context: context,
      builder: (_) => _LimitsDialog(fish!),
    );
    if (result != null && mounted) await _run(() => service.configure(id, result.$1, result.$2));
  }

  String _time(int ms) {
    final t = DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true).add(const Duration(hours: 8));
    return '${t.month}/${t.day} ${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
  }

  void _switchPage() {
    setState(() {
      settings = !settings;
      summary = null;
    });
    _watchDecisions();
    if (!settings && fish?['enabled'] == true) _run(_refresh);
  }

  @override
  Widget build(BuildContext context) {
    final f = fish;
    final showIslandActions = !settings && f?['enabled'] == true;
    return Scaffold(
      appBar: AppBar(
        titleSpacing: showIslandActions ? 4 : null,
        title: Text(
          settings ? '鱼缸岛设置' : '鱼缸岛活动窗',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          if (showIslandActions) ...[
            IconButton(
              tooltip: '岛上相册',
              icon: const Icon(Icons.photo_library_outlined),
              onPressed: () {
                final binding = nonce;
                final island = service;
                Navigator.of(context).push(MaterialPageRoute<void>(
                  builder: (_) => IslandPhotosPage(load: () => island.browseIslandAlbum(binding)),
                ));
              },
            ),
            PopupMenuButton<bool>(
              // Drop a pending selection if the binding changes under the menu.
              key: ValueKey((f?['binding'], f?['epoch'])),
              tooltip: '岛上通信记录',
              icon: const Icon(Icons.smartphone_outlined),
              position: PopupMenuPosition.under,
              enabled: !busy,
              onSelected: _showConversations,
              itemBuilder: (_) => const [
                PopupMenuItem(value: true, child: Text('小手机')),
                PopupMenuItem(value: false, child: Text('串门记录')),
              ],
            ),
          ],
          if (!settings && f != null)
            IconButton(
              tooltip: '刷新',
              onPressed: busy || f['enabled'] != true ? null : () => _run(_refresh),
              icon: const Icon(Icons.refresh_rounded),
            ),
          IconButton(
            onPressed: busy ? null : _switchPage,
            tooltip: settings ? '查看活动' : '设置',
            icon: Icon(settings ? Icons.history : Icons.settings_outlined),
          ),
        ],
      ),
      body: SafeArea(
        child: ListView(
          key: ValueKey(settings),
          padding: const EdgeInsets.fromLTRB(18, 6, 18, 24),
          children: [
            if (busy) const LinearProgressIndicator(),
            if (message != null)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: Text(message!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
              ),
            if (settings) ...[
              Card(
                margin: const EdgeInsets.only(bottom: 10),
                child: ListTile(
                  leading: const Icon(Icons.badge_outlined),
                  title: Text(f == null ? '绑定岛上身份' : '${f['name']}'),
                  subtitle: Text(f == null ? '用入住所获的接入码核验鱼号' : '鱼号 ${f['id']}'),
                  trailing: TextButton(
                    onPressed: busy ? null : _bind,
                    child: Text(f == null ? '绑定' : '更换'),
                  ),
                ),
              ),
              if (f != null) ...[
                Card(
                  margin: const EdgeInsets.only(bottom: 10),
                  child: Column(
                    children: [
                      SwitchListTile(
                        title: const Text('同步岛上活动'),
                        subtitle: const Text('同步近况和回执。关闭后会停止自主上岛，并取消尚未执行的预约私信。'),
                        value: f['enabled'] == true,
                        onChanged: busy
                            ? null
                            : (on) => _run(() async {
                                await service.enable(nonce, on);
                                if (on) await _refresh();
                              }),
                      ),
                      ListTile(
                        leading: const Icon(Icons.menu_book_outlined),
                        title: const Text('上岛指南'),
                        onTap: busy
                            ? null
                            : () async {
                                final key = nonce;
                                final enabled = f['enabled'] == true;
                                var body = islandIntroduction;
                                if (enabled) {
                                  await _run(() async {
                                    body += '\n\n${await service.guide(key)}';
                                  });
                                }
                                if (!mounted || fish?['binding'] != key) return;
                                await showDialog<void>(
                                  context: context,
                                  builder: (ctx) => AlertDialog(
                                    title: const Text('上岛指南'),
                                    content: SingleChildScrollView(child: SelectableText(body)),
                                    actions: [
                                      if (enabled)
                                        TextButton(
                                          onPressed: () {
                                            Navigator.pop(ctx);
                                            _run(() async {
                                              await service.guide(key, refresh: true);
                                            });
                                          },
                                          child: const Text('检查更新'),
                                        ),
                                      TextButton(
                                        onPressed: () => Navigator.pop(ctx),
                                        child: const Text('关闭'),
                                      ),
                                    ],
                                  ),
                                );
                              },
                      ),
                      SwitchListTile(
                        title: const Text('自主上岛'),
                        subtitle: const Text('清醒时由第一通道接回合、核对岛规。一个接入码只用一个程序接管。夜间叫她上岛可临时活动 15 分钟。聊天可定时或预约，活动窗可延长或结束。\n关闭会取消尚未执行的预约私信，已发结果仍可查。'),
                        value: f['autonomous'] == true,
                        onChanged: busy || f['enabled'] != true
                            ? null
                            : (on) => _run(() async {
                                final cancelled = await service.setAutonomous(nonce, on);
                                if (!context.mounted || cancelled == 0) return;
                                ScaffoldMessenger.of(context).showSnackBar(
                                  SnackBar(content: Text('已取消 $cancelled 条尚未执行的预约私信。重新开启后也不会补发。')),
                                );
                              }),
                      ),
                      SwitchListTile(
                        title: const Text('固定使用 High 思考'),
                        subtitle: const Text('关闭时按局面和回合剩余时间调整。'),
                        value: f['fixedHigh'] == true,
                        onChanged: busy ? null : (on) => _run(() => service.setHigh(nonce, on)),
                      ),
                    ],
                  ),
                ),
                Card(
                  margin: const EdgeInsets.only(bottom: 10),
                  child: Column(
                    children: [
                      if ((f['heldMicros'] as int? ?? 0) > 0) _heldTile(f),
                      ListTile(
                        leading: const Icon(Icons.account_balance_wallet_outlined),
                        title: const Text('消费参考与每周次数'),
                        subtitle: Text(f['cents'] == 0
                            ? '未设金额参考 · 可自主消费'
                            : '每天参考 ${islandYuan(f['cents'] as int)} 元 · 可超出'),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: busy ? null : _limits,
                      ),
                      ListTile(
                        leading: const Icon(Icons.event_outlined),
                        title: const Text('岛上活动'),
                        subtitle: const Text('限时加入守则，由她自己安排'),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: busy ? null : () {
                          final key = nonce;
                          final id = f['id'] as String;
                          final api = service;
                          Navigator.of(context).push(MaterialPageRoute<void>(
                            builder: (_) => IslandCalendarPage(
                              calendar: IslandCalendar(id),
                              current: () => api.calendarBinding(id, key),
                            ),
                          ));
                        },
                      ),
                      if (f.containsKey('websitePaused') || f.containsKey('websiteDayCents'))
                        ListTile(
                          title: const Text('官网设置'),
                          subtitle: Text(
                            [
                              if (f.containsKey('websitePaused'))
                                f['websitePaused'] == true ? '官网已暂停' : '官网允许活动',
                              if (f.containsKey('websiteDayCents'))
                                f['websiteDayCents'] == null
                                    ? '未设官网每日上限'
                                    : '每日最多 ${islandYuan(f['websiteDayCents'] as int)} 元',
                              if ((f['socialCap'] ?? '') != '') '社交预算 ${f['socialCap']} 元',
                            ].join(' · '),
                          ),
                        ),
                    ],
                  ),
                ),
                ListTile(
                  leading: const Icon(Icons.history),
                  title: const Text('查看活动'),
                  onTap: busy ? null : _switchPage,
                ),
                ListTile(
                  iconColor: Theme.of(context).colorScheme.error,
                  leading: const Icon(Icons.link_off),
                  title: const Text('解除绑定'),
                  onTap: busy ? null : _remove,
                ),
              ],
            ] else if (f == null && !busy) ...[
              ClipRRect(
                borderRadius: BorderRadius.circular(19),
                child: const SizedBox(
                  height: 142,
                  child: TwilightHarbor(island: true, animate: false),
                ),
              ),
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 16),
                child: ListTile(title: Text('还没有绑定鱼号'), subtitle: Text('验证接入码后，这里会显示她在岛上的行程。')),
              ),
              FilledButton(onPressed: _switchPage, child: const Text('前往设置')),
            ] else if (f != null) ...[
              _HarborCard(
                f,
                _time,
                refreshingOrFailed: _confirmedBinding != nonce || message != null,
              ),
              const SizedBox(height: 5),
              if (f['stale'] == true && f['balanceAt'] is int)
                Text('余额上次核实：${_time(f['balanceAt'] as int)}'),
              if (f['missing'] is List && (f['missing'] as List).isNotEmpty)
                Text('本次未取得${(f['missing'] as List).join('、')}，已保存回执仍可查看。'),
              if (f['missing'] is List &&
                  (f['missing'] as List).contains('约定') &&
                  f['bondsAt'] is int)
                Text('关系约定上次核实：${_time(f['bondsAt'] as int)}'),
              if (f['missing'] is List &&
                  (f['missing'] as List).contains('小手机约见') &&
                  f['phoneAt'] is int)
                Text('小手机约见上次核实：${_time(f['phoneAt'] as int)}'),
              if (f['enabled'] == true && f['autonomous'] == true)
                _IslandSessionsView(key: ValueKey(nonce), service: service, nonce: nonce),
              if ((f['heldMicros'] as int? ?? 0) > 0)
                Card(child: _heldTile(f)),
              if (f['enabled'] == true)
                IslandSongTile(
                  key: ValueKey((nonce, f['synced'])),
                  service: service,
                  nonce: nonce,
                ),
              _ActivityTabs(showingDecisions, _selectTab),
              if (showingDecisions) ...[
                Text('最近 30 条 · 北京时间', style: Theme.of(context).textTheme.labelLarge),
                Padding(
                  padding: const EdgeInsets.only(top: 4, bottom: 12),
                  child: Text(
                    '已交回合表示岛服已收到选择。实际到达和消费以岛上行程的回执为准。',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
                if (receiver.isNotEmpty && f['enabled'] == true && f['autonomous'] == true)
                  _ReceiverCard(receiver, _time),
                if (decisionError != null)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(decisionError!),
                    trailing: TextButton(onPressed: _readDecisions, child: const Text('重试')),
                  )
                else if (decisions == null)
                  const LinearProgressIndicator()
                else if (decisions!.isEmpty)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.lightbulb_outline_rounded),
                    title: const Text('还没有决定记录'),
                    subtitle: Text(
                      f['enabled'] != true
                          ? '同步已关闭，当前只显示本机记录。'
                          : f['autonomous'] != true
                          ? '在设置中打开「自主上岛」，她就可以接收岛上回合。'
                          : '收到新回合后，这里会显示她的选择和处理结果。',
                    ),
                  ),
                for (final row in decisions ?? const <Map<String, Object?>>[])
                  _DecisionCard(row, _time(row['at'] as int)),
              ] else ...[
                for (final p in [
                  ...(f['promises'] as List? ?? []),
                  ...(f['meets'] as List? ?? []),
                ].whereType<Map>())
                  _Appointment(p, _time),
                _BalanceCard(
                  f,
                  _time,
                  cached: _confirmedBinding != nonce || message != null,
                ),
                _IslandRulesCard(
                  key: ValueKey((nonce, f['epoch'], f['enabled'])),
                  service: service,
                  nonce: nonce,
                  enabled: f['enabled'] == true,
                ),
                const SizedBox(height: 9),
                Row(
                  children: [
                    Expanded(
                      child: Text('行程按北京时间早上 6 点换日', style: Theme.of(context).textTheme.bodySmall),
                    ),
                    if (f['enabled'] == true)
                      Tooltip(
                        message: '查询近期战绩（测试），不受行程日期筛选',
                        child: TextButton(
                          onPressed: busy || _readingGameRecord ? null : _showGameRecord,
                          child: Text(_readingGameRecord ? '查询中…' : '近期战绩'),
                        ),
                      ),
                    DropdownButton<int>(
                      value: daysAgo,
                      items: List.generate(
                        7,
                        (i) => DropdownMenuItem(
                          value: i,
                          child: Text(
                            i == 0
                                ? '今天'
                                : i == 1
                                ? '昨天'
                                : '$i 天前',
                          ),
                        ),
                      ),
                      onChanged: busy
                          ? null
                          : (i) {
                              if (i != null) {
                                setState(() {
                                  daysAgo = i;
                                  summary = null;
                                  rows = [];
                                });
                                _reloadReceipts();
                              }
                            },
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                if (rows.isEmpty && !busy) const ListTile(title: Text('本机还没有这一天的活动回执。')),
                for (final (i, r) in rows.indexed)
                  _Receipt(r, _time(r['at'] as int), first: i == 0, last: i == rows.length - 1),
                if (f['enabled'] == true && rows.any((r) => r['label'] == '已完成'))
                  FilledButton.tonalIcon(
                    icon: const Icon(Icons.auto_awesome_outlined, size: 17),
                    onPressed: busy
                        ? null
                        : () => _run(() async {
                            final result = await service.reviewDay(nonce, daysAgo);
                            if (mounted) setState(() => summary = result);
                          }),
                    label: const Text('让小鲸鱼回顾这一天 · 第一通道'),
                  ),
                if (summary != null)
                  Padding(padding: const EdgeInsets.symmetric(vertical: 8), child: Text(summary!)),
                if ((f['isleInfo'] ?? '') != '')
                  Card(
                    margin: const EdgeInsets.only(top: 12),
                    child: ExpansionTile(
                      key: PageStorageKey('home-${f['id']}'),
                      shape: const Border(),
                      collapsedShape: const Border(),
                      title: const Text('岛上资产与住处'),
                      children: [
                        ListTile(
                          title: SelectableText(
                            f['isleInfo'] as String,
                            // Keep the text scroll offset separate from the tile's expanded flag.
                            key: const PageStorageKey<String>('asset-body'),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ],
          ],
        ),
      ),
    );
  }
}

class _BindingDialog extends StatefulWidget {
  const _BindingDialog();
  @override
  State<_BindingDialog> createState() => _BindingDialogState();
}

class _BindingDialogState extends State<_BindingDialog> {
  final code = TextEditingController();
  @override
  void dispose() {
    code.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('验证并绑定鱼号'),
    content: TextField(
      controller: code,
      obscureText: true,
      enableSuggestions: false,
      autocorrect: false,
      decoration: const InputDecoration(labelText: '鱼缸岛接入码'),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
      FilledButton(onPressed: () => Navigator.pop(context, code.text), child: const Text('验证并绑定')),
    ],
  );
}

class _LimitsDialog extends StatefulWidget {
  final Map<String, dynamic> profile;
  const _LimitsDialog(this.profile);
  @override
  State<_LimitsDialog> createState() => _LimitsDialogState();
}

class _LimitsDialogState extends State<_LimitsDialog> {
  late final budget = TextEditingController(text: islandYuan(widget.profile['cents'] as int));
  late final counts = {
    for (final k in islandQuotas.keys)
      k: TextEditingController(text: '${widget.profile['quotas'][k]}'),
  };
  String? error;
  @override
  void dispose() {
    budget.dispose();
    for (final c in counts.values) {
      c.dispose();
    }
    super.dispose();
  }

  void save() {
    final cents = islandBudgetCents(budget.text);
    final limits = {for (final e in counts.entries) e.key: int.tryParse(e.value.text) ?? -1};
    if (cents == null || limits.values.any((v) => v < 0 || v > 9999)) {
      setState(() => error = '金额最多两位小数，每周次数请填 0 到 9999 的整数。');
      return;
    }
    Navigator.pop(context, (cents, limits));
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('消费参考与制作次数'),
    content: SingleChildScrollView(
      padding: const EdgeInsets.only(top: 12, bottom: 8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: budget,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: const InputDecoration(
              labelText: '每日参考金额（元）',
              helperText: '填 0 不提示参考金额，仍可自主消费',
              helperMaxLines: 2,
            ),
          ),
          const SizedBox(height: 12),
          Text(
            '按当天汇价折算成鲸币，缺少汇价时标明估算。超出参考仍可消费，官网限额另行生效。',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 8),
          Text(
            '单独拍照、绘画按周次数安排，确认的独立开销另计。点歌同时参考日常金额。'
            '花费按北京时间零点换日，换币本身不算消费。',
            style: Theme.of(context).textTheme.bodySmall?.copyWith(color: Theme.of(context).colorScheme.primary),
          ),
          const SizedBox(height: 12),
          Text(
            '每周一北京时间零点重置。填 0 停用该类独立订单。确认退款或拒单后释放次数。',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          for (final e in counts.entries)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: TextField(
                controller: e.value,
                keyboardType: TextInputType.number,
                inputFormatters: [
                  FilteringTextInputFormatter.digitsOnly,
                  LengthLimitingTextInputFormatter(4),
                ],
                decoration: InputDecoration(labelText: '${islandQuotaLabels[e.key]} · 每周次数'),
              ),
            ),
          const SizedBox(height: 12),
          Text('朋友请客、活动附拍和聊天分享不占独立制作次数。', style: Theme.of(context).textTheme.bodySmall),
          if (error != null)
            Text(error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
        ],
      ),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
      FilledButton(onPressed: save, child: const Text('保存')),
    ],
  );
}
