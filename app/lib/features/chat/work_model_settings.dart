import 'package:flutter/material.dart';

import '../../core/agent/work_model.dart';
import '../../core/ai/first_channel_route.dart';
import '../../core/database/app_database.dart';
import '../../core/storage/secure_config.dart';

/// The work window has no separate credentials or model overrides. The
/// per-turn usage menu shows which model actually produced that turn.
class WorkModelSettings extends StatefulWidget {
  const WorkModelSettings(this.db, {super.key});
  final AppDatabase db;
  @override
  State<WorkModelSettings> createState() => _WorkModelSettingsState();
}

class _WorkModelSettingsState extends State<WorkModelSettings> {
  String? summary;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final first = await WorkModel.read(widget.db);
    final models = <String>[];
    try {
      final plan = await FirstChannelPlan.read(SecureConfig.instance);
      if (plan.enabled && plan.apiKey.trim().isNotEmpty && plan.model.trim().isNotEmpty) {
        models.add('订阅 · ${plan.model.trim()}');
      }
    } catch (_) {
      // An unavailable subscription profile leaves the first channel usable.
    }
    models.add('第一通道 · ${first.model.apiName}');
    models.add('思考力度 · ${first.effort.label}');
    if (mounted) setState(() => summary = models.join('\n'));
  }

  @override
  Widget build(BuildContext context) => ListTile(
    title: const Text('跟随第一通道'),
    subtitle: Text(summary ?? '正在读取模型设置…'),
  );
}
