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
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 14, 4, 9),
          child: Text('QQ群点歌', style: theme.textTheme.titleSmall),
        ),
        for (final t in _items)
          if (t.state == 'approved')
            FilledButton.tonal(
              onPressed: _busy.contains(t.id) ? null : () => _act(t, true),
              child: Text('继续制作已批准的 ${t.description}'),
            )
          else
            Card(
              margin: const EdgeInsets.only(bottom: 8),
              clipBehavior: Clip.antiAlias,
              child: Ink(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [
                      colors.primary.withAlpha(34),
                      colors.primary.withAlpha(6),
                    ],
                  ),
                ),
                padding: const EdgeInsets.all(15),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Wrap(
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 10,
                      runSpacing: 5,
                      children: [
                        Text(t.description, style: theme.textTheme.titleMedium),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: colors.primary.withAlpha(29),
                            borderRadius: BorderRadius.circular(16),
                          ),
                          child: Text(
                            '等你决定',
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: colors.primary,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '${t.where} · ${t.who}',
                      style: theme.textTheme.bodySmall,
                    ),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 10,
                      children: [
                        FilledButton.tonal(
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
