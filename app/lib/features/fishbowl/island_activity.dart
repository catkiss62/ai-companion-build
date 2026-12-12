part of 'fishbowl_page.dart';

/// The same observation can remain on the device after syncing is disabled.
/// Keep both timestamps and the sync indicator on the artwork itself.
class _HarborCard extends StatelessWidget {
  const _HarborCard(this.fish, this.time, {required this.refreshingOrFailed});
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
    final when = data['when']?.toString().isNotEmpty == true
        ? data['when']
        : data['due'] is int
        ? time(data['due'] as int)
        : '时间待定';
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
              '$when',
              textAlign: TextAlign.right,
              style: TextStyle(color: c.primary),
            ),
          ),
        ],
      ),
    );
  }
}

class _BalanceCard extends StatelessWidget {
  const _BalanceCard(this.fish);
  final Map<String, dynamic> fish;

  @override
  Widget build(BuildContext context) {
    final f = fish;
    final c = Theme.of(context).colorScheme;
    final orders = (f['orders'] as List? ?? []).whereType<Map>();
    final pending = orders.where((item) => item['state'] != 'done').isNotEmpty;
    final hasCap = (f['socialCap'] ?? '') != '';
    final paid = (f['spent'] ?? '') != '', balance = (f['piggy'] ?? '') != '';
    final ghost = f['ghostToday'];
    final showGhost = ghost is String && ghost.isNotEmpty;
    if (!paid && !balance && !hasCap && orders.isEmpty && !showGhost) {
      return const SizedBox.shrink();
    }
    Widget money(String label, Object? value) => Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: Theme.of(context).textTheme.bodySmall?.copyWith(color: c.onSurfaceVariant),
          ),
          const SizedBox(height: 2),
          Text('¥ $value', style: Theme.of(context).textTheme.titleMedium),
        ],
      ),
    );
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (paid || balance)
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (paid) money('同步当日已用', f['spent']),
              if (paid && balance) const SizedBox(width: 10),
              if (balance) money('饭票余额', f['piggy']),
            ],
          )
        else
          const Text('岛服账目'),
        if (showGhost)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              '同步当日 · $ghost',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(color: c.onSurfaceVariant),
            ),
          ),
        if (pending || f['stale'] == true)
          Text(
            [if (f['stale'] == true) '岛服旧数据', if (pending) '有在途订单'].join(' · '),
            style: TextStyle(fontSize: 12, color: c.primary),
          ),
      ],
    );
    return Card(
      margin: const EdgeInsets.only(top: 12, bottom: 4),
      child: !hasCap && orders.isEmpty
          ? Padding(padding: const EdgeInsets.all(16), child: content)
          : ExpansionTile(
              key: PageStorageKey('account-${f['id']}'),
              title: content,
              shape: const Border(),
              collapsedShape: const Border(),
              tilePadding: const EdgeInsets.symmetric(horizontal: 15, vertical: 5),
              children: [
                if (hasCap)
                  ListTile(
                    title: const Text('岛服社交额度'),
                    subtitle: Text(
                      '每日 ¥${f['socialCap']}${(f['socialLeft'] ?? '') == '' ? '' : '　当日可用 ¥${f['socialLeft']}'}',
                    ),
                  ),
                if (orders.isNotEmpty) ...[
                  const ListTile(title: Text('本周和在途的自付订单')),
                  for (final row in orders)
                    ListTile(
                      title: Text('${islandQuotaLabels[row['category']] ?? '待分类'} · ${row['n']} 单'),
                      subtitle: Text(
                        '${row['week'] ?? '日期待核对'} 周　${row['state'] == 'done' ? '已完成' : '制作中'}',
                      ),
                    ),
                ],
              ],
            ),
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
                        '${row['label']}${row['spent'] == '' ? '' : '　¥${row['spent']}'}',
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
