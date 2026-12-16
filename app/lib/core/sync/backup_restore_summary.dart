/// Local progress labels. Also used as an allowlist for the portable check
/// report, which must never contain paths, identifiers or exception strings.
const backupRestoreStages = <String, String>{
  'prepare': '准备恢复',
  'picker': '选择备份文件',
  'copy': '复制所选备份',
  'validate': '校验并解包',
  'confirm': '等待确认恢复',
  'freeze': '冻结本机写入',
  'writers': '等待后台写入结束',
  'lock': '检查恢复日志和媒体状态',
  'files': '准备媒体文件',
  'attachments': '准备聊天附件',
  'album': '准备相册',
  'shared_media': '准备共享媒体及本机表情',
  'portable': '准备本机设置和资源',
  'journal': '写入恢复日志',
  'qq': '暂停 QQ',
  'activate': '切换媒体目录',
  'preferences': '恢复本机显示设置',
  'secure': '恢复连接配置',
  'island_binding': '核实鱼缸岛绑定',
  'island_store': '打开本机鱼缸岛资料',
  'island_epoch': '读取当前存档标记',
  'island_inbox': '读取岛照索引',
  'island_photos': '核对鱼缸岛照片',
  'island_recheck': '复核岛照归属',
  'island_stage': '写入岛照恢复标记',
  'island_memories': '核对鱼缸岛记忆',
  'database': '恢复数据库',
  'commit': '提交媒体文件',
  'cleanup': '清理临时文件',
  'sync': '同步本机状态',
  'release': '结束恢复',
};

const backupRestoreOutcomes = <String, String>{
  'success': '完成',
  'failed': '失败',
  'canceled': '取消',
  'recovery_pending': '待恢复',
  'interrupted': '中断',
  'running': '进行中',
};

List<Map<String, Object>> backupRestoreSummary(List<dynamic> attempts) {
  final result = <Map<String, Object>>[];
  for (final row in attempts.reversed.whereType<Map>()) {
    final stage = row['stage'];
    final status = row['status'];
    if (stage is! String ||
        !backupRestoreStages.containsKey(stage) ||
        status is! String ||
        !backupRestoreOutcomes.containsKey(status)) {
      continue;
    }
    final elapsed = row['elapsed'];
    final times = <String, int>{};
    if (elapsed is Map) {
      for (final step in backupRestoreStages.keys) {
        final time = elapsed[step];
        if (time is int && time >= 0) times[step] = time;
      }
    }
    final entry = <String, Object>{
      'stage': stage,
      'status': status,
      'elapsed': times,
    };
    for (final key in const [
      'startedAt',
      'totalMs',
      'atLeastMs',
      'availableMiB',
      'writerChanges',
    ]) {
      final n = row[key];
      if (n is int && n >= 0) entry[key] = n;
    }
    result.add(entry);
    if (result.length == 3) break;
  }
  return result.reversed.toList(growable: false);
}
