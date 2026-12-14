part of 'fishbowl_page.dart';

class _ActivityTabs extends StatelessWidget {
  const _ActivityTabs(this.decisions, this.onSelect);
  final bool decisions;
  final ValueChanged<bool> onSelect;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context), c = theme.colorScheme;
    final narrow =
        MediaQuery.sizeOf(context).width < 346 || MediaQuery.textScalerOf(context).scale(14) > 17;
    Widget tab(bool value, IconData icon, String title) {
      final selected = decisions == value;
      final color = selected ? c.onPrimaryContainer : c.onSurfaceVariant;
      return Expanded(
        child: Semantics(
          selected: selected,
          button: true,
          child: Material(
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
              side: selected ? BorderSide(color: c.primary.withAlpha(60)) : BorderSide.none,
            ),
            color: selected ? c.primaryContainer : Colors.transparent,
            child: InkWell(
              borderRadius: BorderRadius.circular(12),
              onTap: () => onSelect(value),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 48),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      if (!narrow) ...[
                        Icon(icon, size: 17, color: color),
                        const SizedBox(width: 7),
                      ],
                      Flexible(
                        child: Text(
                          title,
                          textAlign: TextAlign.center,
                          style: theme.textTheme.labelLarge?.copyWith(
                            color: color,
                            fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Container(
      margin: const EdgeInsets.only(top: 10, bottom: 13),
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(color: c.surfaceContainer, borderRadius: BorderRadius.circular(16)),
      child: Row(
        children: [
          tab(false, Icons.route_outlined, '岛上行程'),
          tab(true, Icons.tips_and_updates_outlined, '她的决定'),
        ],
      ),
    );
  }
}

class _DecisionCard extends StatelessWidget {
  const _DecisionCard(this.row, this.date);
  final Map<String, Object?> row;
  final String date;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context), c = theme.colorScheme;
    final title = (row['title'] ?? '').toString().trim();
    final detail = (row['detail'] ?? '').toString().trim();
    final state = (row['state'] ?? '').toString().trim();
    final (icon, color) = switch (state) {
      '已完成' || '已到达' || '已发送' || '已读' || '已邀约' => (Icons.check_circle_outline_rounded, const Color(0xff92ded1)),
      '本机未执行' || '本机限制' || '参数待核' || '尚未适配' || '岛服拒绝' ||
      '未提交' || '未办成' || '没办成' || '超时' || '已拦截' || '未发出' || '未执行' => (Icons.error_outline_rounded, c.error),
      '主动略过' ||
      '已取消' ||
      '已撤回' ||
      '已暂停' ||
      '已跳过' ||
      '已关闭' => (Icons.do_not_disturb_alt_outlined, c.onSurfaceVariant),
      '在路上' || '已出发' => (Icons.near_me_outlined, c.primary),
      '已交回合' || '已申请' || '已受理' => (Icons.outgoing_mail, c.primary),
      '已退款' => (Icons.account_balance_wallet_outlined, c.onSurfaceVariant),
      '制作中' || '查找中' || '待确认' || '部分完成' || '部分提交' ||
      '待执行' ||
      '待核对' ||
      '待重试' ||
      '待核实' ||
      '待考虑' => (Icons.schedule_rounded, const Color(0xffeac39a)),
      _ => (Icons.bubble_chart_outlined, c.primary),
    };

    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.all(15),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              spacing: 8,
              runSpacing: 7,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: color.withAlpha(24),
                    borderRadius: BorderRadius.circular(9),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(icon, size: 15, color: color),
                        const SizedBox(width: 5),
                        Flexible(
                          child: Text(
                            state.isEmpty ? '待核对' : state,
                            style: theme.textTheme.labelMedium?.copyWith(color: color),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                Text(date, style: theme.textTheme.bodySmall?.copyWith(color: c.onSurfaceVariant)),
              ],
            ),
            const SizedBox(height: 9),
            Text(title.isEmpty ? '岛上决定' : title, style: theme.textTheme.titleMedium),
            if (row['travelTime'] case final String timing) ...[
              const SizedBox(height: 5),
              Text(timing, style: theme.textTheme.bodySmall?.copyWith(color: c.primary)),
            ],
            if (detail.isNotEmpty && detail != title) ...[
              const SizedBox(height: 5),
              Text(
                detail,
                style: theme.textTheme.bodyMedium?.copyWith(height: 1.5, color: c.onSurfaceVariant),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// The activity feed is not an availability probe. Read the listener's local
/// counters only. A successfully answered empty poll is still a connection.
class _ReceiverCard extends StatelessWidget {
  const _ReceiverCard(this.stats, this.time);
  final Map<String, Object?> stats;
  final String Function(int) time;
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context), c = theme.colorScheme;
    int value(String key) => stats[key] is int ? stats[key] as int : 0;
    String at(String key) => value(key) > 0 ? time(value(key)) : '暂无记录';
    final stage = switch (stats['lastStage']) {
      'poll' => '接收回合',
      'prepare' => '准备回合',
      'model' => '调用模型',
      'read' => '读取岛情',
      'validate' => '核对行动',
      'answer' => '交回答案',
      'receipt' => '同步回执',
      'agency' => '申请回合',
      _ => '处理回合',
    };
    final issue = switch (stats['problem']) {
      'limit' => '岛服限流',
      'gateway' => '网关暂时不可用',
      'network' => '网络连接失败',
      'timeout' => '等待超时',
      'auth' => '请核对接入码',
      'occupied' => '接入码可能正被其他程序使用',
      'off' => '岛上暂停服务',
      'stale' => '只收到缓存数据',
      'malformed' => '返回格式异常',
      'request' => '请求未成功',
      'local' => '本机处理异常',
      _ => '',
    };
    final http = value('http');
    final delayed = value('retryAt') > DateTime.now().millisecondsSinceEpoch;
    final title = issue.isNotEmpty
        ? '$stage · $issue${http > 0 ? ' ($http)' : ''}'
        : value('inflight') > 0
        ? '正在处理岛上回合'
        : value('received') == 0 && value('lastPollAt') > 0
        ? '已连通过，尚未收到回合'
        : '岛上回合记录';
    final color = issue.isEmpty ? c.primary : c.error;
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 14),
      decoration: BoxDecoration(
        color: color.withAlpha(12),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: color.withAlpha(35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                issue.isEmpty ? Icons.sensors_rounded : Icons.info_outline_rounded,
                size: 18,
                color: color,
              ),
              const SizedBox(width: 7),
              Expanded(
                child: Text(title, style: theme.textTheme.titleSmall?.copyWith(color: color)),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            '上次连通  ${at("lastPollAt")}\n收到回合  ${at("lastTurnAt")}    已答复  ${at("lastAnswerAt")}',
            style: theme.textTheme.bodySmall?.copyWith(height: 1.6),
          ),
          if (issue.isNotEmpty && delayed)
            Text('预计 ${at("retryAt")} 再试', style: theme.textTheme.bodySmall),
          if (value('malformed') > 0 || value('expired') > 0)
            Text(
              '累计格式异常 ${value("malformed")} 次 · 过期 ${value("expired")} 次',
              style: theme.textTheme.bodySmall,
            ),
        ],
      ),
    );
  }
}
