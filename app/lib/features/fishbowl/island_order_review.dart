part of 'fishbowl_page.dart';

String _heldAmount(int micros) =>
    (micros / 1000000).toStringAsFixed(6).replaceFirst(RegExp(r'0{1,4}$'), '');

/// Load this on demand, keeping account details off the scrolling timeline.
/// Read-only reconciliation may finish after the sheet has been dismissed.
class IslandOrderReviewSheet extends StatefulWidget {
  const IslandOrderReviewSheet({
    super.key,
    required this.readOrders,
    required this.recheck,
  });

  final Future<List<IslandPendingOrder>> Function() readOrders;
  final Future<String> Function(String ref) recheck;

  @override
  State<IslandOrderReviewSheet> createState() => _IslandOrderReviewSheetState();
}

class _IslandOrderReviewSheetState extends State<IslandOrderReviewSheet> {
  List<IslandPendingOrder> _orders = const [];
  String? _checking;
  String? _message;
  bool _loading = true;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load([IslandPendingOrder? item]) async {
    if (_checking != null) return;
    if (item != null) {
      setState(() {
        _checking = item.ref;
        _message = null;
      });
    }
    try {
      final info = item == null ? null : await widget.recheck(item.ref);
      if (!mounted) return;
      final orders = await widget.readOrders();
      if (!mounted) return;
      setState(() {
        _orders = orders;
        _message = info;
        _failed = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _orders = const [];
        _failed = true;
        _message = e is IslandError ? e.message : '暂时无法读取核对结果，请稍后再试。';
      });
    } finally {
      if (mounted) {
        setState(() {
          _loading = false;
          _checking = null;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SafeArea(
      child: FractionallySizedBox(
        heightFactor: .68,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
          children: [
            Row(
              children: [
                Expanded(
                  child: Text('核对岛上订单', style: theme.textTheme.titleLarge),
                ),
                IconButton(
                  tooltip: '关闭',
                  icon: const Icon(Icons.close_rounded),
                  onPressed: () => Navigator.of(context).pop(),
                ),
              ],
            ),
            const SizedBox(height: 6),
            const Text('这里只查订单和回执，不会重新购买。预留金额会暂时占用本机预算，实际费用以岛服结算为准。'),
            const SizedBox(height: 16),
            if (_message != null)
              Semantics(
                liveRegion: true,
                child: Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Text(
                    _message!,
                    style: TextStyle(color: theme.colorScheme.primary),
                  ),
                ),
              ),
            if (_loading)
              const LinearProgressIndicator()
            else if (_failed)
              OutlinedButton(
                onPressed: () {
                  setState(() => _loading = true);
                  unawaited(_load());
                },
                child: const Text('重新读取'),
              )
            else if (_orders.isEmpty)
              const Text('目前没有可单独核对的媒体或立绘订单。其他活动的预留会随岛服回执更新。')
            else
              for (final order in _orders)
                Card(
                  margin: const EdgeInsets.only(bottom: 8),
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '${order.label}  ·  预留 ¥${_heldAmount(order.heldMicros)}',
                          style: theme.textTheme.titleMedium,
                        ),
                        const SizedBox(height: 6),
                        Text('${order.day}  ·  ${order.status}'),
                        const SizedBox(height: 8),
                        Align(
                          alignment: Alignment.centerRight,
                          child: FilledButton.tonalIcon(
                            onPressed: _checking == null
                                ? () => _load(order)
                                : null,
                            icon: const Icon(
                              Icons.fact_check_outlined,
                              size: 18,
                            ),
                            label: Text(
                              _checking == order.ref ? '正在核对…' : '核对这笔',
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
          ],
        ),
      ),
    );
  }
}
