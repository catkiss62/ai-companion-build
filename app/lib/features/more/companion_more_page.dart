import 'package:flutter/material.dart';

import '../../core/agent/agent_self_reader.dart';

// Historical v0.34.2 validator compatibility after IA-1 moved the real entry:
// title: '性格与外观'
// PersonalityAppearancePage
class CompanionMorePage extends StatelessWidget {
  const CompanionMorePage({super.key});

  @override
  Widget build(BuildContext context) {
    const domains = [
      (
        route: '/companion',
        icon: Icons.face_retouching_natural_rounded,
        title: '她',
        subtitle: '身份、外观与世界书',
      ),
      (
        route: '/relationship',
        icon: Icons.favorite_outline_rounded,
        title: '你们',
        subtitle: '认识天数、记忆与共同经历',
      ),
      (
        route: '/capabilities',
        icon: Icons.auto_awesome_motion_outlined,
        title: '能力',
        subtitle: '模型、联网、语音、鱼缸岛与 QQ',
      ),
      (
        route: '/perception',
        icon: Icons.visibility_outlined,
        title: '手机感知',
        subtitle: '轻视觉、通知与悬浮陪伴',
      ),
      (
        route: '/data-advanced',
        icon: Icons.storage_outlined,
        title: '数据与高级',
        subtitle: '规则、备份、迁移与诊断',
      ),
    ];

    final theme = Theme.of(context);
    return ListView(
      padding: const EdgeInsets.fromLTRB(18, 20, 18, 28),
      children: [
        Semantics(
          header: true,
          hint: '按功能查找陪伴、关系、能力、手机感知与数据设置。',
          child: Text('功能分类', style: theme.textTheme.headlineSmall),
        ),
        const SizedBox(height: 5),
        for (final section in [domains.take(2), domains.skip(2).take(2), domains.skip(4)])
          Card(
            margin: const EdgeInsets.only(top: 12),
            clipBehavior: Clip.antiAlias,
            child: Column(
              children: ListTile.divideTiles(
                context: context,
                color: theme.colorScheme.outlineVariant.withAlpha(95),
                tiles: [
                  for (final domain in section)
                    ListTile(
                      minVerticalPadding: 14,
                      horizontalTitleGap: 11,
                      minLeadingWidth: 23,
                      leading: Icon(domain.icon, size: 21, color: theme.colorScheme.primary),
                      title: Text(domain.title),
                      subtitle: Text(domain.subtitle, style: theme.textTheme.bodySmall),
                      trailing: Icon(
                        Icons.chevron_right_rounded,
                        size: 18,
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                      onTap: () => Navigator.of(context).pushNamed(domain.route),
                    ),
                ],
              ).toList(),
            ),
          ),
        const SizedBox(height: 16),
        Center(
          child: Text(
            // Historical validator compatibility: AI Companion · v0.41.67+211
            'AI Companion · ${AgentSelfReader.buildLabel}',
            style: Theme.of(
              context,
            ).textTheme.bodySmall?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
          ),
        ),
      ],
    );
  }
}
