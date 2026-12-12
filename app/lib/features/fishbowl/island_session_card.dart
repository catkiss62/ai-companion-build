part of 'fishbowl_page.dart';

class _IslandSessionsView extends StatefulWidget {
  const _IslandSessionsView({
    super.key,
    required this.service,
    required this.nonce,
  });
  final IslandService service;
  final String nonce;
  @override
  State<_IslandSessionsView> createState() => _IslandSessionsState();
}

class _IslandSessionsState extends State<_IslandSessionsView>
    with WidgetsBindingObserver {
  Timer? _timer;
  bool _reading = false, _editing = false;
  List<IslandSession> _rows = const [];
  int _now = 0;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _listen();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _timer?.cancel();
    if (state == AppLifecycleState.resumed) _listen();
  }

  @override
  void dispose() {
    _timer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void _listen() {
    unawaited(_read());
    _timer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (timer.tick % 5 == 0) unawaited(_read());
      if (_rows.any((s) => !s.done(_now))) {
        setState(() => _now = widget.service.clock().millisecondsSinceEpoch);
      }
    });
  }

  Future<void> _read() async {
    if (_reading) return;
    _reading = true;
    try {
      final data = await widget.service.scheduledSessions(widget.nonce);
      if (mounted && (data.isNotEmpty || _rows.isNotEmpty)) {
        setState(() {
          _rows = data;
          _now = widget.service.clock().millisecondsSinceEpoch;
        });
      }
    } catch (_) {
      if (mounted && _rows.isNotEmpty) setState(() => _rows = const []);
    } finally {
      _reading = false;
    }
  }

  Future<void> _edit(IslandSession s, bool extend) async {
    if (_editing) return;
    setState(() => _editing = true);
    try {
      final delta = await showDialog<int>(
        context: context,
        builder: (ctx) => SimpleDialog(
          title: Text(extend ? '延长活动' : '结束这次安排？'),
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 10),
              child: Text(
                extend ? '单次活动最多 6 小时，沿用原消费预算。' : '恢复日常作息。已提交到岛上的行动仍以回执为准。',
              ),
            ),
            if (extend)
              for (final n in [15, 30, 60])
                SimpleDialogOption(
                  onPressed: () => Navigator.pop(ctx, n),
                  child: Text('再加 $n 分钟'),
                ),
            if (!extend)
              SimpleDialogOption(
                onPressed: () => Navigator.pop(ctx, 0),
                child: const Text('结束安排'),
              ),
            SimpleDialogOption(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('返回'),
            ),
          ],
        ),
      );
      if (delta == null || !mounted) return;
      final result = await widget.service.changeIslandSession(
        widget.nonce,
        extend ? 'extend' : 'stop',
        expectedRef: s.ref,
        minutes: delta,
        messageId: 'card-${DateTime.now().microsecondsSinceEpoch}',
        cancelled: () async => !mounted,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(result)));
      await _read();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('暂时没能确认这次调整。')));
      }
    } finally {
      if (mounted) setState(() => _editing = false);
    }
  }

  @override
  Widget build(BuildContext context) => Column(
    children: [
      for (final s in _rows)
        IslandSessionCard(
          session: s,
          now: _now,
          onExtend: _editing ? null : () => _edit(s, true),
          onStop: _editing ? null : () => _edit(s, false),
        ),
    ],
  );
}

/// Pure rendering keeps the UI independent of the background poll.
class IslandSessionCard extends StatelessWidget {
  const IslandSessionCard({
    super.key,
    required this.session,
    required this.now,
    required this.onExtend,
    required this.onStop,
  });
  final IslandSession session;
  final int now;
  final VoidCallback? onExtend, onStop;
  String _countdown(int ms) {
    final seconds = (ms + 999) ~/ 1000;
    String pair(int n) => n.toString().padLeft(2, '0');
    return '${seconds ~/ 3600}:${pair(seconds ~/ 60 % 60)}:${pair(seconds % 60)}';
  }

  @override
  Widget build(BuildContext context) {
    final s = session;
    final at = now;
    final theme = Theme.of(context);
    final c = theme.colorScheme;
    final upcoming = s.start > at;
    final done = s.done(at);
    final left = s.remaining(at);
    final total = s.fixed ? s.end - s.start : s.duration;
    return Container(
      margin: const EdgeInsets.only(top: 10, bottom: 6),
      padding: const EdgeInsets.fromLTRB(16, 13, 16, 9),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(21),
        border: Border.all(color: c.primary.withValues(alpha: .15)),
        gradient: LinearGradient(
          colors: [
            c.primaryContainer.withValues(alpha: .56),
            c.tertiaryContainer.withValues(alpha: .26),
          ],
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                upcoming ? Icons.event_available_rounded : Icons.timer_outlined,
                color: c.primary,
                size: 19,
              ),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  '限时上岛 · ${s.phase(at)}',
                  style: theme.textTheme.labelLarge?.copyWith(color: c.primary),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            s.aim,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.titleMedium,
          ),
          const SizedBox(height: 3),
          Text(
            upcoming
                ? '北京时间 ${islandSessionTime(s.start)} 开始'
                : s.fixed
                ? '北京时间 ${islandSessionTime(s.end)} 结束'
                : '累计在线 ${s.duration ~/ 60000} 分钟 · 最晚 ${islandSessionTime(s.end)} 结束',
            style: theme.textTheme.bodySmall,
          ),
          if (!done) ...[
            const SizedBox(height: 8),
            if (!upcoming)
              LinearProgressIndicator(
                value: (1 - left / total).clamp(0.0, 1.0),
                minHeight: 4,
                borderRadius: BorderRadius.circular(4),
              ),
            Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 6,
              children: [
                Text(
                  '${upcoming ? "距开始" : "剩余"} ${_countdown(left)}',
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
                TextButton(onPressed: onExtend, child: const Text('延长')),
                TextButton(
                  onPressed: onStop,
                  child: Text(upcoming ? '取消预约' : '提前结束'),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
