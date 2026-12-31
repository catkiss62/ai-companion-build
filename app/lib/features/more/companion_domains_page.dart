import '../singing/singing_backdrop.dart';
import '../singing/singing_records_page.dart';
import '../video/video_records_page.dart';
import 'package:flutter/material.dart';

import '../memory/memory_page.dart';
import '../valley/valley_link_page.dart';
import 'commission_workspace_page.dart';
import '../illustration/illustration_settings_page.dart';
import '../reference/reference_library_page.dart';
import '../relationship/relationship_page.dart';
import '../self/personality_appearance_page.dart';
import '../settings/sticker_settings_page.dart';
import '../settings/settings_category_pages.dart' show DeviceDataSettingsPage, DiagnosticsDevelopmentSettingsPage;
import '../settings/rule_layers_page.dart';
import '../settings/cedar_toy_settings_page.dart';
import '../fishbowl/fishbowl_page.dart';
import '../settings/qq_private_settings_page.dart';

class CompanionDomainPage extends StatelessWidget {
  const CompanionDomainPage({super.key});

  @override
  Widget build(BuildContext context) => _DomainList(
        description: '她是谁、她正在形成怎样的自己。',
        entries: [
          _DomainEntry(
            icon: Icons.face_retouching_natural_rounded,
            title: '外观与动态状态',
            subtitle: '固定外观与动态状态实验设置',
            onTap: () => _push(context, const PersonalityAppearancePage()),
          ),
          _DomainEntry(
            icon: Icons.rule_folder_outlined,
            title: '七大规则',
            subtitle: '查看与编辑七大规则',
            onTap: () => _push(context, const RuleLayersPage()),
          ),
          _DomainEntry(
            icon: Icons.auto_stories_outlined,
            title: '世界书',
            subtitle: '可编辑、可开关的性格、动作、幽默与表达模块',
            onTap: () => _push(context, const ReferenceLibraryPage()),
          ),
        ],
      );
}

class RelationshipDomainPage extends StatelessWidget {
  const RelationshipDomainPage({super.key});

  @override
  Widget build(BuildContext context) => _DomainList(
        description: '关系时间、共同经历、记忆与没说完的话。',
        entries: [
          _DomainEntry(
            icon: Icons.favorite_outline_rounded,
            title: '你们之间',
            subtitle: '近期连续性、关系事件和未完成话题',
            onTap: () => _push(context, const RelationshipPage()),
          ),
          _DomainEntry(
            icon: Icons.memory_rounded,
            title: '长期记忆',
            subtitle: '认识天数、用户画像、共同经历与 AI Self',
            onTap: () => _push(context, const MemoryPage()),
          ),
          _DomainEntry(
            icon: Icons.menu_book_outlined,
            title: '世界书与参考资料',
            subtitle: '人物、世界与按需查阅的背景资料',
            onTap: () => _push(context, const ReferenceLibraryPage()),
          ),
        ],
      );
}

class CapabilitiesDomainPage extends StatelessWidget {
  const CapabilitiesDomainPage({super.key});

  @override
  Widget build(BuildContext context) => _DomainList(
        description: '她能调用的模型、联网、识图与语音能力。',
        entries: [
          _DomainEntry(
            icon: Icons.tune_rounded,
            title: '模型、联网、识图与 TTS',
            subtitle: '设置模型通道、联网、识图与语音',
            onTap: () => Navigator.of(context).pushNamed('/settings'),
          ),
          _DomainEntry(
            icon: Icons.video_library_outlined,
            title: '视频记录',
            subtitle: '查看 B站和相册视频的阅读摘要与分段笔记',
            onTap: () => _push(context, const VideoRecordsPage()),
          ),
          _DomainEntry(
            icon: Icons.library_music_outlined,
            title: '唱歌记录',
            subtitle: '管理本地歌声模型，查看和播放点过的歌',
            onTap: () => Navigator.of(context).push(SingingBackdropRoute(builder: (_) => const SingingRecordsPage())),
          ),
          _DomainEntry(
            icon: Icons.emoji_emotions_outlined,
            title: '表情包',
            subtitle: '本地图库导入、启用与单聊表达强度',
            onTap: () => _push(context, const StickerSettingsPage()),
          ),
          _DomainEntry(
            icon: Icons.auto_awesome_outlined,
            title: '生图',
            subtitle: '出图服务、主动附图和日记配图',
            onTap: () => _push(context, const IllustrationSettingsPage()),
          ),
          _DomainEntry(
            icon: Icons.water_outlined,
            title: '鱼缸岛',
            subtitle: '上岛指南、自主活动和消费设置',
            onTap: () => _push(context, const FishbowlPage(settings: true)),
          ),
          _DomainEntry(
            icon: Icons.landscape_outlined,
            title: '小鲸鱼山谷',
            subtitle: '绑定本机居民，核对鱼获和生活记录',
            onTap: () => _push(context, const ValleyLinkPage()),
          ),
          _DomainEntry(
            icon: Icons.sports_esports_outlined,
            title: 'Cedar Toy 游戏厅',
            subtitle: '连接小机、测试游戏列表并管理绑定码',
            onTap: () => _push(context, const CedarToySettingsPage()),
          ),
          _DomainEntry(icon:Icons.forum_outlined,title:'QQ 接入',subtitle:'连接开关、回复模型、群聊与档案',
            onTap:()=>_push(context,const QqPrivateSettingsPage())),
          _DomainEntry(icon:Icons.folder_open_outlined,title:'工作区',subtitle:'委托记录、报告和私人技能',onTap:()=>_push(context,const CommissionWorkspacePage())),
        ],
      );
}

class PerceptionDomainPage extends StatelessWidget {
  const PerceptionDomainPage({super.key});

  @override
  Widget build(BuildContext context) => _DomainList(
        description: '她能从这台手机感知到什么，以及当前连接是否健康。',
        entries: [
          _DomainEntry(
            icon: Icons.visibility_outlined,
            title: '权限与系统状态',
            subtitle: '轻视觉、通知、当前 App、悬浮陪伴与生命周期',
            onTap: () => Navigator.of(context).pushNamed('/system'),
          ),
        ],
      );
}

class DataAdvancedDomainPage extends StatelessWidget {
  const DataAdvancedDomainPage({super.key});

  @override
  Widget build(BuildContext context) => _DomainList(
        description: '管理备份、设备迁移与运行诊断。',
        entries: [
          _DomainEntry(
            icon: Icons.rule_folder_outlined,
            title: '七大规则',
            subtitle: '查看与编辑七大规则',
            onTap: () => _push(context, const RuleLayersPage()),
          ),
          _DomainEntry(
            icon: Icons.swap_horiz_rounded,
            title: '备份与恢复',
            subtitle: '轻量备份、完整存档和本地图片库与歌曲库',
            onTap: () => Navigator.of(context).pushNamed('/transfer'),
          ),
          _DomainEntry(
            icon: Icons.devices_other_outlined,
            title: '设备与数据',
            subtitle: '设备接管、权限与数据管理',
            onTap: () => _push(context, const DeviceDataSettingsPage()),
          ),
          _DomainEntry(
            icon: Icons.psychology_alt_outlined,
            title: '内在状态诊断',
            subtitle: 'Thought、Desire、生命周期与主动联系调试',
            onTap: () => Navigator.of(context).pushNamed('/inner'),
          ),
          _DomainEntry(
            icon: Icons.science_outlined,
            title: '记忆测试',
            subtitle: '在隔离数据中测试记忆召回与模型作答',
            onTap: () => Navigator.of(context).pushNamed('/memory-benchmark'),
          ),
          _DomainEntry(
            icon: Icons.build_circle_outlined,
            title: '诊断与开发',
            subtitle: 'AI 判断测试、自检、诊断报告与运行维护',
            onTap: () => _push(context, const DiagnosticsDevelopmentSettingsPage()),
          ),
          _DomainEntry(
            icon: Icons.health_and_safety_outlined,
            title: '真机自检',
            subtitle: '权限、API、存储和设备能力检查',
            onTap: () => Navigator.of(context).pushNamed('/preflight'),
          ),
          _DomainEntry(
            icon: Icons.fact_check_outlined,
            title: '综合验收',
            subtitle: '检查本地语音、设备感知、悬浮窗和后台运行',
            onTap: () => Navigator.of(context).pushNamed('/checkpoint'),
          ),
        ],
      );
}

void _push(BuildContext context, Widget page) {
  Navigator.of(context).push(MaterialPageRoute(builder: (_) => page));
}

class _DomainList extends StatelessWidget {
  const _DomainList({required this.description, required this.entries});

  final String description;
  final List<Widget> entries;

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.fromLTRB(18, 12, 18, 28),
      children: [
        Text(
          description,
          style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
        ),
        const SizedBox(height: 12),
        Card(
          margin: EdgeInsets.zero,
          clipBehavior: Clip.antiAlias,
          child: Column(
            children: ListTile.divideTiles(
              context: context,
              color: Theme.of(context).colorScheme.outlineVariant.withAlpha(95),
              tiles: entries,
            ).toList(),
          ),
        ),
      ],
    );
  }
}

class _DomainEntry extends StatelessWidget {
  const _DomainEntry({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return ListTile(
      minVerticalPadding: 13,
      horizontalTitleGap: 11,
      minLeadingWidth: 23,
      leading: Icon(icon, size: 21, color: Theme.of(context).colorScheme.primary),
      title: Text(title),
      subtitle: Text(subtitle, style: Theme.of(context).textTheme.bodySmall),
      trailing: Icon(Icons.chevron_right_rounded, size: 18,
          color: Theme.of(context).colorScheme.onSurfaceVariant),
      onTap: onTap,
    );
  }
}
