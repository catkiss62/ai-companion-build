import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/database/app_database.dart';
import 'qq_singing_requests.dart';
import 'singing_request.dart';
import 'singing_request_panel.dart';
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
  int _revision = 0;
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
    final revision = _revision;
    try {
      final all = await requests.appTickets();
      final rows = all
          .where(
            (r) =>
                r.state == 'pending' ||
                (r.state == 'approved' &&
                    !r.dispatched &&
                    widget.singer.forRequest(r.renderRequest) == null),
          )
          .toList();
      if (!mounted || revision != _revision) return;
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
        SingingRequest? selected;
        if (t.state == 'pending') {
          await showSingingRequestPanel(
            context,
            groupRequest: t.request,
            onSubmit: (_, request, _) async {
              SingingService.validatedLink(request, t.approvalId);
              selected = request;
              return true;
            },
          );
          if (selected == null || !mounted) return;
        }
        await requests.approve(t, widget.singer, selected: selected);
      } else {
        await requests.decline(t);
      }
      if (!mounted) return;
      _revision++;
      setState(() {
        _items.removeWhere((row) => row.id == t.id);
        _snapshot = _items.map((row) => row.encode()).join();
      });
    } catch (e) {
      await _read();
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
          if (t.state == 'approved')
            TextButton(
              onPressed: _busy.contains(t.id) ? null : () => _act(t, true),
              child: Text('继续制作已批准的 ${t.description}'),
            )
          else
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
                    const Text('等你决定'),
                    Wrap(
                      children: [
                        TextButton(
                          onPressed: _busy.contains(t.id)
                              ? null
                              : () => _act(t, true),
                          child: const Text('同意并选音源'),
                        ),
                        TextButton(
                          onPressed: _busy.contains(t.id)
                              ? null
                              : () => _act(t, false),
                          child: const Text('拒绝'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
      ],
    );
  }
}
