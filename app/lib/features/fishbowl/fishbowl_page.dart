import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/fishbowl/island_client.dart';
import '../../core/fishbowl/island_service.dart';
import '../../core/fishbowl/island_store.dart';

import '../../core/fishbowl/island_guide.dart';

class FishbowlPage extends StatefulWidget {
  const FishbowlPage({super.key, this.settings = false, this.service});
  final bool settings;
  final IslandService? service;
  @override
  State<FishbowlPage> createState() => _FishbowlPageState();
}

class _FishbowlPageState extends State<FishbowlPage> {
  IslandService get service => widget.service ?? IslandService.instance;
  late bool settings = widget.settings;
  Map<String, dynamic>? fish;
  List<Map<String, Object?>> rows = [];
  String? message;
  String? summary;
  bool busy = false;
  int daysAgo = 0;
  String get nonce => fish!['binding'] as String;

  @override
  void initState() {
    super.initState();
    _run(() async {
      await _load();
      if (!settings && fish?['enabled'] == true) await service.refresh(nonce);
    });
  }

  Future<void> _load() async {
    final next = await service.current();
    final history = next == null
        ? <Map<String, Object?>>[]
        : await service.day(next['binding'] as String, daysAgo);
    if (!mounted) return;
    setState(() {
      if (fish?['binding'] != next?['binding']) summary = null;
      fish = next;
      rows = history;
    });
  }

  Future<void> _run(Future<void> Function() task) async {
    if (busy) return;
    setState(() {
      busy = true;
      message = null;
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
    if (mounted)
      setState(() {
        busy = false;
        message = error;
      });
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
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('解绑'),
          ),
        ],
      ),
    );
    if (ok == true && mounted) await _run(() => service.unbind(id));
  }

  Future<void> _limits() async {
    final id = nonce;
    final result = await showDialog<(int, Map<String, int>)>(
      context: context,
      builder: (_) => _LimitsDialog(fish!),
    );
    if (result != null && mounted)
      await _run(() => service.configure(id, result.$1, result.$2));
  }

  String _time(int ms) {
    final t = DateTime.fromMillisecondsSinceEpoch(
      ms,
      isUtc: true,
    ).add(const Duration(hours: 8));
    return '${t.month}/${t.day} ${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
  }

  void _switchPage() {
    setState(() {
      settings = !settings;
      summary = null;
    });
    if (!settings && fish?['enabled'] == true)
      _run(() => service.refresh(nonce));
  }

  @override
  Widget build(BuildContext context) {
    final f = fish;
    return Scaffold(
      appBar: AppBar(
        title: Text(settings ? '鱼缸岛设置' : '鱼缸岛活动窗'),
        actions: [
          IconButton(
            onPressed: busy ? null : _switchPage,
            tooltip: settings ? '查看活动' : '设置',
            icon: Icon(settings ? Icons.history : Icons.settings_outlined),
          ),
        ],
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            if (busy) const LinearProgressIndicator(),
            if (message != null)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: Text(
                  message!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
            if (settings) ...[
              ListTile(
                leading: const Icon(Icons.badge_outlined),
                title: Text(f == null ? '绑定岛上身份' : '${f['name']}'),
                subtitle: Text(f == null ? '用入住所获的接入码核验鱼号' : '鱼号 ${f['id']}'),
                trailing: TextButton(
                  onPressed: busy ? null : _bind,
                  child: Text(f == null ? '绑定' : '更换'),
                ),
              ),
              if (f != null) ...[
                SwitchListTile(
                  title: const Text('同步岛上活动'),
                  subtitle: const Text('打开活动窗时读取岛服的状态和回执。'),
                  value: f['enabled'] == true,
                  onChanged: busy
                      ? null
                      : (on) => _run(() async {
                          await service.enable(nonce, on);
                          if (on) await service.refresh(nonce);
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
                              content: SingleChildScrollView(
                                child: SelectableText(body),
                              ),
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
                  subtitle: const Text('清醒时由第一通道接岛上回合。核对岛规后上线，同一接入码只能由一个程序接管。'),
                  value: f['autonomous'] == true,
                  onChanged: busy || f['enabled'] != true
                      ? null
                      : (on) => _run(() => service.setAutonomous(nonce, on)),
                ),
                SwitchListTile(
                  title: const Text('固定使用 High 思考'),
                  subtitle: const Text('关闭时按局面和回合剩余时间调整。'),
                  value: f['fixedHigh'] == true,
                  onChanged: busy
                      ? null
                      : (on) => _run(() => service.setHigh(nonce, on)),
                ),
                if ((f['heldMicros'] as int? ?? 0) > 0)
                  ListTile(
                    title: const Text('待核对扣款'),
                    subtitle: Text(
                      '${((f['heldMicros'] as int) / 1000000).toStringAsFixed(4)} 元，仍占用本机预算。',
                    ),
                  ),
                ListTile(
                  leading: const Icon(Icons.account_balance_wallet_outlined),
                  title: const Text('本机消费预算与周次数'),
                  subtitle: Text(
                    '每日 ${islandYuan(f['cents'] as int)} 元 · 岛服限额同时生效',
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: busy ? null : _limits,
                ),
                if (f.containsKey('websitePaused') ||
                    f.containsKey('websiteDayCents'))
                  ListTile(
                    title: const Text('官网设置'),
                    subtitle: Text(
                      [
                        if (f.containsKey('websitePaused'))
                          f['websitePaused'] == true ? '官网已暂停' : '官网允许活动',
                        if (f.containsKey('websiteDayCents'))
                          f['websiteDayCents'] == null
                              ? '每日不限额'
                              : '每日最多 ${islandYuan(f['websiteDayCents'] as int)} 元',
                        if ((f['socialCap'] ?? '') != '')
                          '社交预算 ${f['socialCap']} 元',
                      ].join(' · '),
                    ),
                  ),
                ListTile(
                  leading: const Icon(Icons.history),
                  title: const Text('查看活动'),
                  onTap: busy ? null : _switchPage,
                ),
                ListTile(
                  leading: const Icon(Icons.link_off),
                  title: const Text('解除绑定'),
                  onTap: busy ? null : _remove,
                ),
              ],
            ] else if (f == null && !busy) ...[
              const ListTile(
                title: Text('还没有绑定鱼号'),
                subtitle: Text('验证接入码后，这里会显示她在岛上的行程。'),
              ),
              FilledButton(onPressed: _switchPage, child: const Text('前往设置')),
            ] else if (f != null) ...[
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(
                  '${f['name']} · ${f['enabled'] == true ? '已开启同步' : '同步已关闭'}',
                ),
                subtitle: Text('上次同步 ${_time(f['synced'] as int)}（北京时间）'),
                trailing: IconButton(
                  tooltip: '刷新',
                  onPressed: busy || f['enabled'] != true
                      ? null
                      : () => _run(() => service.refresh(nonce)),
                  icon: const Icon(Icons.refresh),
                ),
              ),
              if (const {
                'paused',
                'benched',
                'in_town',
                'not_connected',
              }.contains(f['state']))
                ListTile(
                  title: const Text('岛服连接状态'),
                  subtitle: Text(
                    const {
                      'paused': '主人已在岛服暂停',
                      'benched': '岛服暂缓接管',
                      'in_town': '已在线',
                      'not_connected': '当前未接管',
                    }[f['state']]!,
                  ),
                ),
              if ('${f['now'] ?? ''}'.isNotEmpty)
                ListTile(
                  title: Text(
                    f['nowAt'] is int
                        ? '岛服近况 · ${_time(f['nowAt'] as int)}'
                        : '上次同步时',
                  ),
                  subtitle: Text('${f['now']}'),
                ),
              if (f['spent'] != '' || f['piggy'] != '')
                ListTile(
                  title: const Text('岛服账目'),
                  subtitle: Text(
                    [
                      if (f['spent'] != '') '同步当日已用 ¥${f['spent']}',
                      if (f['piggy'] != '')
                        '饭票余额 ¥${f['piggy']}${f['stale'] == true ? '（岛服旧数据）' : ''}',
                    ].join('　'),
                  ),
                ),
              if ((f['socialCap'] ?? '') != '')
                ListTile(
                  title: const Text('岛服社交额度'),
                  subtitle: Text(
                    '每日 ¥${f['socialCap']}${(f['socialLeft'] ?? '') == '' ? '' : '　当日可用 ¥${f['socialLeft']}'}',
                  ),
                ),
              if ((f['orders'] as List).isNotEmpty)
                ExpansionTile(
                  title: const Text('本周和在途的自付订单'),
                  children: [
                    for (final row in (f['orders'] as List).whereType<Map>())
                      ListTile(
                        title: Text(
                          '${islandQuotaLabels[row['category']] ?? '待分类'} · ${row['n']} 单',
                        ),
                        subtitle: Text(
                          '${row['week'] ?? '日期待核对'} 周　${row['state'] == 'done' ? '已完成' : '制作中'}',
                        ),
                      ),
                  ],
                ),
              if ((f['isleInfo'] ?? '') != '')
                ExpansionTile(
                  title: const Text('岛上资产与住处'),
                  children: [
                    ListTile(title: SelectableText(f['isleInfo'] as String)),
                  ],
                ),
              if(f['stale']==true && f['balanceAt'] is int) Text('余额上次核实：${_time(f['balanceAt'] as int)}'),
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
              for (final p in [
                ...(f['promises'] as List? ?? []),
                ...(f['meets'] as List? ?? []),
              ].whereType<Map>())
                ListTile(
                  leading: const Icon(Icons.event_available),
                  title: Text('${p['state'] ?? "约定"} · ${p['who']}'),
                  subtitle: Text(
                    '${p['when']?.toString().isNotEmpty == true
                        ? p['when']
                        : p['due'] is int
                        ? _time(p['due'] as int)
                        : "时间待定"}　${p['what']}',
                  ),
                ),
              const Divider(),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '岛上行程',
                      style: Theme.of(context).textTheme.titleMedium,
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
                              });
                              _run(() async {});
                            }
                          },
                  ),
                ],
              ),
              const Text('北京时间早上 6 点换日'),
              if (rows.isEmpty && !busy)
                const ListTile(title: Text('本机还没有这一天的活动回执。')),
              for (final r in rows)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(
                    r['label'] == '已完成'
                        ? Icons.check_circle_outline
                        : Icons.receipt_long_outlined,
                  ),
                  title: Text(
                    '${r['detail'] == '' ? r['action'] : r['detail']}',
                  ),
                  subtitle: Text(
                    '${_time(r['at'] as int)}　${r['label']}${r['spent'] == '' ? '' : '　¥${r['spent']}'}',
                  ),
                ),
              if (f['enabled'] == true && rows.any((r) => r['label'] == '已完成'))
                OutlinedButton(
                  onPressed: busy
                      ? null
                      : () => _run(() async {
                          final result = await service.reviewDay(
                            nonce,
                            daysAgo,
                          );
                          if (mounted) setState(() => summary = result);
                        }),
                  child: const Text('让小鲸鱼回顾这一天 · 第一通道'),
                ),
              if (summary != null)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Text(summary!),
                ),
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
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        onPressed: () => Navigator.pop(context, code.text),
        child: const Text('验证并绑定'),
      ),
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
  late final budget = TextEditingController(
    text: islandYuan(widget.profile['cents'] as int),
  );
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
    final limits = {
      for (final e in counts.entries) e.key: int.tryParse(e.value.text) ?? -1,
    };
    if (cents == null || limits.values.any((v) => v < 0 || v > 9999)) {
      setState(() => error = '金额最多两位小数，每周次数请填 0 到 9999 的整数。');
      return;
    }
    Navigator.pop(context, (cents, limits));
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('本机消费预算'),
    content: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: budget,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: const InputDecoration(
              labelText: '每日饭票预算（元）',
              helperText: '0 表示只允许免费活动',
            ),
          ),
          for (final e in counts.entries)
            TextField(
              controller: e.value,
              keyboardType: TextInputType.number,
              inputFormatters: [
                FilteringTextInputFormatter.digitsOnly,
                LengthLimitingTextInputFormatter(4),
              ],
              decoration: InputDecoration(
                labelText: '${islandQuotaLabels[e.key]} · 每周次数',
              ),
            ),
          if (error != null)
            Text(
              error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(onPressed: save, child: const Text('保存')),
    ],
  );
}
