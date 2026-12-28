part of 'fishbowl_page.dart';

/// The same observation can remain on the device after syncing is disabled.
/// Keep both timestamps and the sync indicator on the artwork itself.
class _HarborCard extends StatelessWidget {
  const _HarborCard(this.fish, this.time, {required this.refreshingOrFailed, required this.onRead});
  final ValueChanged<bool>? onRead;
  final bool refreshingOrFailed;
  final Map<String, dynamic> fish;
  final String Function(int) time;

  @override
  Widget build(BuildContext context) {
    final f = fish;
    final enabled = f['enabled'] == true;
    final stamp = f['synced'] as int;
    final fresh = enabled && !refreshingOrFailed && stamp > 0 && f['stale'] != true;
    final online = fresh && f['state'] == 'in_town' && f['websitePaused'] != true;
    final connection = {
      'paused': '主人已在岛服暂停',
      'benched': '岛服暂缓接管',
      'in_town': online ? '已在线' : (stamp > 0 ? '上次同步时在线' : '在线状态待核实'),
      'not_connected': '当前未接管',
      'disabled': '岛服已停用',
      'reported': '岛服审核中',
    }[f['websitePaused'] == true ? 'paused' : f['state']];
    final open = f['isleOpen'], here = f['isleHere'];
    final location = open == false
        ? '岛上暂未开放'
        : here == true
        ? '在鱼缸岛上'
        : here == false
        ? '暂不在岛上'
        : '位置待确认';
    final line = (f['now'] ?? '').toString().trim();
    // The legacy town can report idle at home while the island flag is true.
    final now =
        open == false || here == false || line.isEmpty || (here == true && line.startsWith('在家歇着'))
        ? location
        : line;
    final hint = (f['isleHint'] ?? '').toString().trim();
    final sync = enabled ? '已开启同步' : '同步已关闭';
    final active = online && f['autonomous'] == true && here == true && open != false;
    const muted = TextStyle(fontSize: 12, height: 1.45, color: Color(0xffe0d7ef));
    return ClipRRect(
      borderRadius: BorderRadius.circular(19),
      child: Stack(
        alignment: Alignment.centerLeft,
        children: [
          const Positioned.fill(child: TwilightHarbor(island: true)),
          const Positioned.fill(
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  colors: [Color(0xff272341), Color(0xf52c264a), Color(0x002c264a)],
                  stops: [0, .39, .77],
                ),
              ),
            ),
          ),
          FractionallySizedBox(
            widthFactor: .76,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(17, 15, 4, 15),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        width: 7,
                        height: 7,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: active ? const Color(0xff92ded1) : const Color(0xffeac39a),
                        ),
                      ),
                      const SizedBox(width: 7),
                      Expanded(
                        child: Text(
                          '${f['name']} · $sync',
                          style: muted.copyWith(fontSize: 13, fontWeight: FontWeight.w600),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 7),
                  Text(
                    fresh || stamp == 0 ? now : '上次记录 · $now',
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 19,
                      fontWeight: FontWeight.w600,
                      height: 1.4,
                      shadows: [Shadow(color: Colors.black38, blurRadius: 4)],
                    ),
                  ),
                  const SizedBox(height: 6),
                  if (f['divisionLine'] case final String division)
                    Text(fresh ? division : '上次记录 · $division', style: muted),
                  if (hint.isNotEmpty && hint != now && (open == false || here != true))
                    Text(hint, style: muted),
                  if (connection != null || now != location || enabled)
                    Text(
                      [
                        ?connection,
                        if (now != location) location,
                        if (enabled && f['autonomous'] != null)
                          f['autonomous'] == true ? '自主上岛已开' : '自主上岛已关',
                      ].join(' · '),
                      style: muted,
                    ),
                  if (line == now && f['nowAt'] is int && time(f['nowAt'] as int) != time(stamp))
                    Text('${time(f['nowAt'] as int)} 近况', style: muted),
                  Text(stamp > 0 ? '${time(stamp)} 同步（北京时间）' : '尚未同步', style: muted),
                ],
              ),
            ),
          ),
          // Share the existing card height so receipts keep their position.
          if (enabled)
            Align(
              alignment: Alignment.centerRight,
              heightFactor: 1,
              child: FractionallySizedBox(
                widthFactor: .24,
                child: Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (final phone in [false, true])
                        FilledButton(
                          onPressed: onRead == null ? null : () => onRead!(phone),
                          style: FilledButton.styleFrom(
                            foregroundColor: Colors.white,
                            backgroundColor: const Color(0xe0373255),
                            side: const BorderSide(color: Color(0x66e0d7ef)),
                            padding: const EdgeInsets.symmetric(horizontal: 5),
                            minimumSize: const Size(0, 38),
                          ),
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text(phone ? '小手机' : '串门记录'),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _Appointment extends StatelessWidget {
  const _Appointment(this.data, this.time);
  final Map data;
  final String Function(int) time;

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    final when = islandMeetingNoticeTime(
      data['due'],
      promise: data['state'] == '约定',
      label: data['when']?.toString() ?? '',
      format: time,
    );
    return Container(
      margin: const EdgeInsets.only(top: 11),
      padding: const EdgeInsets.symmetric(vertical: 13, horizontal: 15),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(16),
        color: Color.alphaBlend(c.primary.withAlpha(15), c.surfaceContainer),
      ),
      child: Row(
        children: [
          Icon(Icons.event_available_outlined, color: c.primary),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '${data['state'] ?? "约定"} · ${data['who']}',
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(color: c.onSurfaceVariant),
                ),
                if ('${data['what'] ?? ''}'.isNotEmpty)
                  Text('${data['what']}', style: Theme.of(context).textTheme.titleSmall),
              ],
            ),
          ),
          const SizedBox(width: 9),
          Expanded(
            child: Text(
              when.isEmpty ? '时间待定' : when,
              textAlign: TextAlign.right,
              style: TextStyle(color: c.primary),
            ),
          ),
        ],
      ),
    );
  }
}

class _IslandRulesCard extends StatefulWidget {
  const _IslandRulesCard({
    super.key,
    required this.service,
    required this.nonce,
    required this.enabled,
  });
  final IslandService service;
  final String nonce;
  final bool enabled;

  @override
  State<_IslandRulesCard> createState() => _IslandRulesCardState();
}

class _IslandRulesCardState extends State<_IslandRulesCard> {
  Future<({String text, bool spend, bool promise})?>? _read;
  int _revision = 0;

  Future<({String text, bool spend, bool promise})?> _load(int revision) async {
    try {
      return await widget.service.islandRules(
        widget.nonce,
        cancelled: () async => !mounted || revision != _revision,
      );
    } catch (_) {
      // Even an immediate failure can precede the expansion's first frame.
      return null;
    }
  }

  void _toggle(bool open) {
    final rev = ++_revision;
    setState(() {
      _read = open && widget.enabled ? _load(rev) : null;
    });
  }

  @override
  Widget build(BuildContext context) => Card(
    margin: const EdgeInsets.only(top: 4, bottom: 4),
    child: ExpansionTile(
      shape: const Border(),
      collapsedShape: const Border(),
      title: const Text('岛上守则'),
      enabled: widget.enabled,
      subtitle: widget.enabled ? null : const Text('开启同步后可查看'),
      onExpansionChanged: _toggle,
      expandedCrossAxisAlignment: CrossAxisAlignment.start,
      childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
      children: [
        if (_read != null)
          FutureBuilder(
            future: _read,
            builder: (context, snapshot) {
              if (snapshot.connectionState != ConnectionState.done) {
                return const LinearProgressIndicator();
              }
              final data = snapshot.data;
              if (data == null) {
                return TextButton(
                  onPressed: () => _toggle(true),
                  child: const Text('暂时读不到守则，点此重试'),
                );
              }
              final holds = [
                if (data.spend) '请客、送礼等小额消费',
                if (data.promise) '赴约和许诺',
              ];
              return SizedBox(
                width: double.infinity,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SelectableText(data.text.isEmpty ? '当前没有记录文字守则' : data.text),
                    const SizedBox(height: 8),
                    Text(holds.isEmpty ? '未设置需要先确认的事项' : '需要先确认的事项有${holds.join('、')}',
                        style: Theme.of(context).textTheme.bodySmall),
                  ],
                ),
              );
            },
          ),
      ],
    ),
  );
}

class _BalanceCard extends StatelessWidget {
  const _BalanceCard(this.fish, this.time, {required this.cached});

  final Map<String, dynamic> fish;
  final String Function(int) time;
  final bool cached;

  @override
  Widget build(BuildContext context) {
    final f = fish;
    final theme = Theme.of(context), c = theme.colorScheme;
    final muted = theme.textTheme.bodySmall?.copyWith(color: c.onSurfaceVariant);
    final orders = (f['orders'] as List? ?? []).whereType<Map>();
    final pending = orders.any((item) => item['state'] != 'done');
    final hasCap = islandAmount(f['socialCap']).isNotEmpty;
    final spent = islandAmount(f['spent']), piggy = islandAmount(f['piggy']);
    final ghost = f['ghostToday'];
    final showGhost = ghost is String && ghost.isNotEmpty;
    final coins = islandAmount(f['coinBalance']);
    final history = (f['coinHistory'] as List? ?? const []).whereType<Map>();
    final unconfirmed = f['coinPending'];
    final needsCheck = unconfirmed is int && unconfirmed > 0;
    final stale = f['stale'] == true || f['enabled'] != true || cached;
    Widget money(String label, String value) => Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: muted),
        const SizedBox(height: 2),
        Text(value, style: theme.textTheme.titleMedium),
      ],
    );
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 18,
          runSpacing: 7,
          children: [
            money(
              f['coinWalletStale'] == true ? '鲸币余额（旧记录）' : '鲸币余额',
              coins.isEmpty ? '待核实' : '$coins 枚',
            ),
            money('饭票余额', piggy.isEmpty ? '待核实' : '¥ $piggy'),
            if (coins.isEmpty && spent.isNotEmpty) money('岛服当日账单', '¥ $spent'),
          ],
        ),
        const SizedBox(height: 8),
        _DailyAllowance(f),
        if (needsCheck) Text('$unconfirmed 笔待核对', style: muted?.copyWith(color: c.primary)),
        if (showGhost)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text('同步当日 · $ghost', style: muted),
          ),
        if (pending || stale)
          Text(
            [if (stale) '岛服旧数据', if (pending) '有在途订单'].join(' · '),
            style: TextStyle(fontSize: 12, color: c.primary),
          ),
      ],
    );
    return Card(
      margin: const EdgeInsets.only(top: 12, bottom: 4),
      child: ExpansionTile(
        key: PageStorageKey('account-${f['id']}'),
        title: content,
        shape: const Border(),
        collapsedShape: const Border(),
        tilePadding: const EdgeInsets.symmetric(horizontal: 15, vertical: 5),
        children: [
          _WalletDetails(f, time, spent: spent, cached: stale),
          if (history.isNotEmpty) ...[
            ListTile(
              title: Text(f['coinHistoryStale'] == true ? '最近交易（旧记录）' : '最近交易'),
              subtitle: const Text('鲸币钱包共用，明细可能包含其他人的操作。'),
            ),
            for (final entry in history.take(20)) _WalletEntry(entry, time),
          ],
          if (hasCap)
            ListTile(
              title: const Text('岛服社交额度'),
              subtitle: Text(
                '每日 ¥${f['socialCap']}${islandAmount(f['socialLeft']).isEmpty ? '' : '　当日可用 ¥${f['socialLeft']}'}',
              ),
            ),
          if (orders.isNotEmpty) ...[
            const ListTile(title: Text('本周和在途的自付订单')),
            for (final row in orders)
              ListTile(
                title: Text('${islandQuotaLabels[row['category']] ?? '待分类'} · ${row['n']} 单'),
                subtitle: Text('${row['week'] ?? '日期待核对'} 周　${row['state'] == 'done' ? '已完成' : '制作中'}'),
              ),
          ],
        ],
      ),
    );
  }
}

class _DailyAllowance extends StatelessWidget {
  const _DailyAllowance(this.fish);
  final Map<String, dynamic> fish;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final limit = islandAmount(fish['coinLimit']);
    final used = IslandService.verifiedUsage(fish, DateTime.now());
    final qualifier = fish['coinRateEstimated'] == true ? '约 ' : '';
    final left = islandAmount(fish['coinReferenceLeft']);
    final over = islandAmount(fish['coinReferenceOver']);
    final tickets = islandAmount(fish['coinDirectEquivalent']);
    final visual = islandAmount(fish['coinVisualEquivalent']);
    final cents = fish['cents'];
    final assets = [
      for (final field in const {'assetSpent':'今日支出','assetRefunded':'今日退款','assetFrozen':'冻结中'}.entries)
        if ((islandMicros(fish[field.key]) ?? 0) > 0)
          '${field.value} ${islandAmount(fish[field.key])} 鲸币',
    ];
    final displayLimit = [
      if (cents is int && cents >= 0) '¥${islandYuan(cents)}',
      if (limit.isNotEmpty) '$qualifier$limit 鲸币',
    ].join(' · ');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          cents == 0 ? '今日未设消费参考' : '今日消费参考  ${displayLimit.isEmpty ? "待核实" : displayLimit}',
          style: theme.textTheme.bodyMedium,
        ),
        const SizedBox(height: 3),
        Wrap(
          spacing: 12,
          children: [
            Text('已用 ${used.isEmpty ? "待核实" : "$used 鲸币"}', style: theme.textTheme.bodySmall),
            if (tickets.isNotEmpty)
              Text('另付饭票折合约 $tickets 鲸币', style: theme.textTheme.bodySmall),
            if ((islandMicros(visual) ?? 0) > 0)
              Text('其中拍照和绘画约 $visual 鲸币，不占日常参考', style: theme.textTheme.bodySmall),
            if (cents != 0 && (used.isNotEmpty || tickets.isNotEmpty))
              Text(
                over.isNotEmpty ? '超出参考 $qualifier$over 鲸币' :
                    '参考余量 ${left.isEmpty ? "待核实" : "$qualifier$left 鲸币"}',
                style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.primary),
              ),
          ],
        ),
        if (assets.isNotEmpty) ...[
          const SizedBox(height: 4),
          Text('车辆与房产（单独记账）  ${assets.join(' · ')}',
              style: theme.textTheme.bodySmall),
        ],
      ],
    );
  }
}

class _WalletDetails extends StatelessWidget {
  const _WalletDetails(this.fish, this.time, {required this.spent, required this.cached});
  final Map<String, dynamic> fish;
  final String Function(int) time;
  final String spent;
  final bool cached;

  @override
  Widget build(BuildContext context) {
    final fixed = islandAmount(fish['coinRateDay']);
    final last = islandAmount(fish['coinRate']);
    final sync = fish['coinBalanceAt'] ?? fish['synced'];
    final cap = fish['websiteDayCents'];
    final notes = [
      if (fixed.isNotEmpty && islandMicros(fixed)! > 0) '今日换算价  1 鲸币折 ¥$fixed' else '今日换算价待核实',
      if (fish['coinRateEstimated'] == true && fish['coinRateMissing'] == true)
        '未取得汇价，暂按岛服起步价估算，1 鲸币折 ¥${islandAmount(fish['coinRateEstimate'])}'
      else if (fish['coinRateEstimated'] == true)
        '暂按上次核实的汇价估算，1 鲸币折 ¥${islandAmount(fish['coinRateEstimate'])}',
      if (last.isNotEmpty && islandMicros(last)! > 0) '上次同步汇价  1 鲸币折 ¥$last',
      if (sync is int && sync > 0 && fish['coinWalletStale'] != true) '同步时间  ${time(sync)}（北京时间）',
      if ((fish['coinAwaitingReceipt'] ?? 0) > 0)
        '还有 ${fish['coinAwaitingReceipt']} 笔未返回完整金额，收到回执后补记。'
      else if (fish['coinPending'] == 0)
        '暂无待核对的鲸币消费',
      '本机按北京时间零点换日。已用只统计确认的鲸币支出，直接支付的饭票另折算。待核实的订单不算作实付，超出参考也能继续消费。',
    ];
    return Column(
      children: [
        ListTile(title: const Text('本机消费参考'), subtitle: Text(notes.join('\n'))),
        ListTile(
          title: Text(cached ? '上次同步的岛服账单' : '岛服今日账单'),
          subtitle: Text(
            [
              if (spent.isNotEmpty) '¥$spent' else '金额待核实',
              '岛服账单可能包括手动兑换。换币本身不计入本机消费，自动补兑也不重复计算。',
              if (cap is int && cap >= 0)
                '官网每日上限  ¥${islandYuan(cap)}'
              else if (fish.containsKey('websiteDayCents') && cap == null)
                '官网未设每日上限',
              '官网限额由岛服另行执行。',
            ].join('\n'),
          ),
        ),
      ],
    );
  }
}

class _WalletEntry extends StatelessWidget {
  const _WalletEntry(this.entry, this.time);
  final Map entry;
  final String Function(int) time;

  @override
  Widget build(BuildContext context) {
    final at = entry['at'];
    final kind = entry['kind'];
    final label = islandText(entry['label'], 90);
    final coins = islandAmount(entry['coins']);
    final yuan = islandAmount(entry['yuan']);
    final category = switch (entry['auctionPhase'] ?? kind) {
      'frozen' => '竞拍冻结',
      'released' => '竞拍解冻',
      'paid' => '竞拍成交',
      'exchange' => '兑换',
      'purchase' => '消费',
      'refund' => '退款',
      _ => '其他',
    };
    final details = [
      if (at is int && at > 0) time(at),
      if (coins.isNotEmpty) '$coins 鲸币',
      if (yuan.isNotEmpty) kind == 'purchase' && coins.isNotEmpty ? '其中补兑 ¥$yuan' : '¥$yuan',
    ];
    return ListTile(
      dense: true,
      title: Text(
        label.isEmpty
            ? category
            : label.contains(category)
            ? label
            : '$category · $label',
      ),
      subtitle: details.isEmpty ? null : Text(details.join('   ')),
    );
  }
}

class _Receipt extends StatelessWidget {
  const _Receipt(this.row, this.date, {required this.first, required this.last});
  final Map<String, Object?> row;
  final String date;
  final bool first, last;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context), c = theme.colorScheme;
    final failed = row['label'] == '没办成';
    final color = failed ? c.error : c.primary;
    final dot = first ? 9.0 : 6.0;
    return Padding(
      padding: const EdgeInsets.only(left: 1),
      child: Stack(
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Both date and time matter because the activity day starts at 6am.
              SizedBox(
                width: 56,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      date.split(' ').last,
                      style: theme.textTheme.bodySmall?.copyWith(color: c.onSurfaceVariant),
                    ),
                    Text(
                      date.split(' ').first,
                      style: theme.textTheme.bodySmall?.copyWith(fontSize: 11),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 24),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.only(bottom: 20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${row['detail'] == '' ? row['action'] : row['detail']}',
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: c.onSurface,
                          height: 1.5,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        '${row['stage'] ?? row['label']}${row['spent'] == '' ? '' : '　¥${row['spent']}'}',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: failed ? color : c.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
          if (!first || !last)
            Positioned(
              top: first ? 10 : 0,
              bottom: 0,
              left: 60,
              child: Align(
                alignment: Alignment.topCenter,
                child: Container(
                  width: 1,
                  height: last ? 10 : null,
                  color: c.primary.withAlpha(58),
                ),
              ),
            ),
          Positioned(
            top: 10 - dot / 2,
            left: 60.5 - dot / 2,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: color,
                shape: BoxShape.circle,
                boxShadow: first ? [BoxShadow(color: color.withAlpha(50), spreadRadius: 4)] : null,
              ),
              child: SizedBox.square(dimension: dot),
            ),
          ),
        ],
      ),
    );
  }
}
