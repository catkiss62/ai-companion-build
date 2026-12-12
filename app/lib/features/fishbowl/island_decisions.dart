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
      '已完成' || '已到达' => (Icons.check_circle_outline_rounded, const Color(0xff92ded1)),
      '未提交' || '未办成' || '没办成' || '超时' || '已拦截' || '未执行' => (Icons.error_outline_rounded, c.error),
      '已取消' ||
      '已撤回' ||
      '已暂停' ||
      '已跳过' ||
      '已关闭' => (Icons.do_not_disturb_alt_outlined, c.onSurfaceVariant),
      '在路上' || '已出发' => (Icons.near_me_outlined, c.primary),
      '已交回合' || '已申请' || '已受理' => (Icons.outgoing_mail, c.primary),
      '已退款' => (Icons.account_balance_wallet_outlined, c.onSurfaceVariant),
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
