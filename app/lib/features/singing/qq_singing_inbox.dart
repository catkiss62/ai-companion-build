import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/database/app_database.dart';
import 'qq_singing_requests.dart';
import 'singing_service.dart';

class QqSingingInbox extends StatefulWidget {
  const QqSingingInbox({super.key, required this.singer});
  final SingingService singer;
  @override
  State<QqSingingInbox> createState() => _QqSingingInboxState();
}

class _QqSingingInboxState extends State<QqSingingInbox> {
  final requests = QqSingingRequests(AppDatabase.instance);
  Timer? _refresh;
  List<QqSingingTicket> _items = [];
  String _snapshot = '';
  bool _reading = false;
  final _busy = <String>{};
  @override
  void initState() {
    super.initState();
    _read();
    _refresh = Timer.periodic(const Duration(seconds: 5), (_) => _read());
  }

  @override
  void dispose() {
    _refresh?.cancel();
    super.dispose();
  }

  Future<void> _read() async {
    if (_reading) return;
    _reading = true;
    try {
      final all = await requests.appTickets();
      final visible = all.where(
        (r) => !{'ambiguous', 'unavailable'}.contains(r.state),
      );
      final rows = [
        ...visible.where((r) => !{'sent', 'declined'}.contains(r.state)),
        ...visible
            .where((r) => {'sent', 'declined'}.contains(r.state))
            .take(12),
      ];
      if (!mounted) return;
      final snapshot = rows.map((t) => t.encode()).join();
      if (snapshot != _snapshot) {
        setState(() {
          _snapshot = snapshot;
          _items = rows;
        });
      }
    } catch (e) {
      debugPrint('QQ song inbox: ${e.runtimeType}');
    } finally {
      _reading = false;
    }
  }

  Future<void> _act(QqSingingTicket t, bool approve) async {
    if (!_busy.add(t.id)) return;
    setState(() {});
    try {
      if (approve) {
        await requests.approve(t, widget.singer);
      } else {
        await requests.decline(t);
      }
      await _read();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('申请处理失败：$e')));
      }
    } finally {
      _busy.remove(t.id);
      if (mounted) setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_items.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(6, 12, 6, 4),
          child: Text('QQ群点歌', style: Theme.of(context).textTheme.titleMedium),
        ),
        for (final t in _items)
          Card(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    t.description,
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  Text('${t.where} · ${t.who}'),
                  Text(switch (t.state) {
                    'pending' => '等你决定',
                    'production_failed' => '这次歌曲制作失败，可在 App 的唱歌记录查看原因并重试。',
                    'production_interrupted' => '这次制作已中断，可在 App 唱歌记录中继续。',
                    'production_cancelled' => '这次歌曲制作已取消。',
                    'approved' => '已批准 · 可在歌曲记录里查看制作进度',
                    'ready' => '录音已就绪 · 等原群接收',
                    'sent' => '已发回原群',
                    'failed' => '发送失败 · 可在原群再点一次',
                    'uncertain' => '发送结果待确认 · 可在原群再点一次',
                    'sending' => '正在发回原群',
                    'declined' => '已拒绝',
                    _ => t.state,
                  }),
                  if (t.state == 'pending')
                    Wrap(
                      children: [
                        TextButton(
                          onPressed: _busy.contains(t.id)
                              ? null
                              : () => _act(t, true),
                          child: const Text('同意制作'),
                        ),
                        TextButton(
                          onPressed: _busy.contains(t.id)
                              ? null
                              : () => _act(t, false),
                          child: const Text('拒绝'),
                        ),
                      ],
                    ),
                  if (t.state == 'approved' &&
                      !t.dispatched &&
                      widget.singer.forRequest(t.renderRequest) == null)
                    TextButton(
                      onPressed: _busy.contains(t.id)
                          ? null
                          : () => _act(t, true),
                      child: const Text('继续已批准的制作'),
                    ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}
