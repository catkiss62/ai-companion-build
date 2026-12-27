import 'dart:async';
import '../video/shared_video_task.dart';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:uuid/uuid.dart';

import '../../core/database/app_database.dart';
import '../../core/platform/android_bridge.dart';
import '../../core/storage/generated_image_library.dart';
import '../../core/storage/portable_companion_storage.dart';
import '../singing/singing_service.dart';
import '../singing/song_library_page.dart';
import '../../core/sync/snapshot_cache_janitor.dart';
import '../../core/sync/check_pack_export.dart';
import '../../core/sync/backup_restore_summary.dart';
import '../../core/sync/snapshot_service.dart';
import '../../core/sync/device_takeover.dart';
import '../../core/sync/snapshot_restore_coordinator.dart';
import '../../core/phone/calendar_reminder_store.dart';
import 'backup_media_summary.dart';
import 'generated_library_page.dart';

enum _LogKind { info, success, failure }
enum _Library { images, songs }

class TransferPage extends StatefulWidget {
  const TransferPage({super.key, this.database});

  final AppDatabase? database;

  @override
  State<TransferPage> createState() => _TransferPageState();
}

class _TransferPageState extends State<TransferPage> {
  static const int _maxManualBytes = 512 * 1024 * 1024;
  late final db = widget.database ?? AppDatabase.instance;
  final android = AndroidBridge.instance;
  late final SnapshotService snapshots = SnapshotService(db);

  InterruptedExport? _interrupted;
  bool _pendingImport = false;
  bool get _ordinaryUnavailable => importedStandby || _pendingImport || _interrupted != null;
  final _log = <({String text, _LogKind kind})>[];
  bool busy = false;
  bool importedStandby = false;
  bool includeIslandSummary = true;
  String _restoreStatus = '';
  late Future<List<Map<String, Object>>> _history = _recentAttempts();

  Future<List<Map<String, Object>>> _recentAttempts() async =>
      backupRestoreSummary(await android.backupRestoreRecent());

  void _progress(String label) {
    if (mounted) setState(() => _restoreStatus = label);
  }

  @override
  void initState() {
    super.initState();
    unawaited(SnapshotCacheJanitor.clean());
    unawaited(_restoreStandbyUiState());
  }

  Future<void> _syncRemindersSafely() async {
    try {
      if (!await CalendarReminderStore(db).sync()) {
        _append('数据状态已更新，提醒响铃暂未能全部排入系统；请检查闹钟权限。');
      }
    } catch (_) {
      _append('数据状态已更新，本机提醒将在下次打开应用时重新同步。');
    }
  }

  Future<bool> _restoreStandbyUiState({bool requireActive = false}) async {
    final state = await db.transferPageState();
    if (!mounted) return false;
    setState(() {
      importedStandby = state.standby;
      _interrupted = state.interrupted;
      _pendingImport = state.pendingImport;
    });
    if (requireActive && _ordinaryUnavailable) {
      _append('本机当前不能保存或恢复普通备份，请先处理接管状态。');
      return false;
    }
    return true;
  }

  Future<void> _deleteCachePath(String path) async {
    try {
      final file = File(path);
      if (await file.exists()) await file.delete();
    } catch (_) {
      // App-private cache cleanup is best effort and must never break takeover.
    }
  }

  void _append(String text, {_LogKind kind = _LogKind.info}) {
    if (!mounted) return;
    final now = TimeOfDay.now().format(context);
    setState(() => _log.add((text: '[$now] $text', kind: kind)));
  }

  Future<void> _waitForStateWriters({Future<void> Function(String)? onBlocked}) async {
    final wait = Stopwatch()..start();
    var lastHeldKey = '';
    while (wait.elapsed < const Duration(seconds: 90)) {
      final key = await db.blockingTransferWriter();
      if (key == null) {
        if (wait.elapsedMilliseconds >= 3000) {
          unawaited(AndroidBridge.instance.noteLeaseRecovery(
              'transfer_slow', wait.elapsedMilliseconds, 'writer'));
        }
        return;
      }
      if (key != lastHeldKey) await onBlocked?.call(key);
      lastHeldKey = key;
      await Future<void>.delayed(const Duration(milliseconds: 400));
    }
    unawaited(AndroidBridge.instance.noteLeaseRecovery(
        'transfer_timeout', wait.elapsedMilliseconds, 'writer'));
    throw StateError(
      '当前仍有聊天、记忆或后台整理正在写入（阻塞项：'
      '${lastHeldKey.isEmpty ? 'unknown' : lastHeldKey}），'
      '请等这一轮完成后重试。',
    );
  }

  Future<bool> _confirmLineageReplacement(SnapshotMetadata metadata) async {
    final local = await db.transferStateIdentity();
    if (metadata.lineageId == local.lineageId) return true;
    if (await db.isPristineForLineageAdoption()) return true;
    if (!mounted) return false;
    return await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (context) => AlertDialog(
            title: const Text('替换本机现有关系数据？'),
            content: const Text(
              '这个状态包属于另一段 Companion 数据谱系。继续会用发送设备的完整关系、记忆和聊天替换本机当前内容。'
              '\n\n本机安装身份会保留，但原来的这段关系数据不会与新状态自动合并。',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('确认替换'),
              ),
            ],
          ),
        ) ??
        false;
  }

  Future<bool> _confirmIncompleteArchive(SnapshotMetadata metadata) async {
    if (metadata.hasCompleteArchiveState) return true;
    if (!mounted) return false;
    return await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (context) => AlertDialog(
            title: const Text('这是旧版状态包'),
            content: const Text(
              '这个包不包含她的自主联网记录、查手机浏览器历史和私人相册。'
              '\n\n继续导入会清空本机这三类内容，避免把另一段关系的数据混进来；聊天、记忆等旧包已有内容仍会正常恢复。',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('了解并继续'),
              ),
            ],
          ),
        ) ??
        false;
  }

  Future<LegacyResourceMode?> _reviewLocalFiles(
    LegacyResourcePreview? resources, Iterable<Object?> rows,
  ) async {
    final songs = await SingingService.inspectBackupRecordings(rows);
    if (!mounted) return null;
    final canAdd = resources != null &&
        (resources.canAddModel || resources.missingPacks > 0);
    if (resources == null && songs.missing == 0) {
      return LegacyResourceMode.keepDevice;
    }
    final paragraphs = <String>[
      if (songs.missing > 0)
        '有 ${songs.missing} 首歌曲在备份和 App 内均未找到匹配的录音。开启本地歌曲库后，恢复时会尝试从下载目录找回。换机或重装后，请在「图片库与歌曲库」授权原歌曲目录。没有对应的 WAV 时只能保留歌曲记录。',
      if (resources != null) ...[
        '旧备份不会覆盖本机已安装的立绘和表情包，也不会更改收集的表情。',
        if (resources.hasModel)
          resources.canAddModel ? '可以补入菜菜立绘。' : '保留本机立绘，不替换菜菜模型。',
        if (resources.missingPacks + resources.existingPacks > 0)
          '普通表情包可补入 ${resources.missingPacks} 个，同名保留 ${resources.existingPacks} 个。',
        if (canAdd) '选择「只保留本机」会跳过旧包内的立绘和表情文件。',
      ],
    ];
    return showDialog<LegacyResourceMode>(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: const Text('恢复前检查'),
        content: SingleChildScrollView(child: Text(paragraphs.join('\n\n'))),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
          if (canAdd)
            TextButton(
              onPressed: () => Navigator.pop(context, LegacyResourceMode.keepDevice),
              child: const Text('只保留本机'),
            ),
          FilledButton(
            onPressed: () => Navigator.pop(context, canAdd
                ? LegacyResourceMode.addMissing : LegacyResourceMode.keepDevice),
            child: Text(canAdd ? '补入缺少的资源' : '继续'),
          ),
        ],
      ),
    );
  }

  Future<SnapshotImportResult?> _importPath(
    String path, {
    required bool allowLegacy,
  }) async {
    LegacyResourceMode? selected;
    final metadata = await snapshots.inspectBundle(path, allowLegacy: allowLegacy,
        onLocalFiles: (resources, rows) async {
          selected = await _reviewLocalFiles(resources, rows);
        });
    final mode = selected;
    if (mode == null) {
      _append('已取消导入，不改变本机数据。');
      return null;
    }
    if (!await _confirmIncompleteArchive(metadata)) {
      _append('已取消导入，不改变本机数据。');
      return null;
    }
    final allowReplace = await _confirmLineageReplacement(metadata);
    if (!allowReplace) {
      _append('已取消导入，不改变本机数据。');
      return null;
    }

    if (!mounted) return null;
    final time = metadata.createdAt.toLocal().toString().split('.').first;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('导入加密接管包？'),
        content: SingleChildScrollView(child: Text(
          '来源设备 ${metadata.sourceDeviceId}\n创建时间 $time\n'
          '来源第 ${metadata.sourceGeneration} 代，接管后本机进入第 ${metadata.sourceGeneration + 1} 代。'
          '\n\n导入会替换本机资料，完成后先保持待机。请确认这是最后导出的文件。其他设备上的离线副本仍可能可用。',
        )),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('确认导入')),
        ],
      ),
    );
    if (confirmed != true || !mounted) return null;
    final token = await db.acquireTransferFreeze(purpose: 'manual_import');
    try {
      await _waitForStateWriters();
      if (!await db.ownsTransferFreeze(token)) throw StateError('接管状态已变化。');
      final result = await snapshots.importBundle(
        path,
        legacyMode: mode,
        allowLineageReplacement: true,
        allowLegacy: allowLegacy,
      );
      if (result.recoveryPending) throw const SnapshotRecoveryRequired();
      if (result.metadata.missingMediaWarning.isNotEmpty) _append(result.metadata.missingMediaWarning);
      if (result.completionWarning.isNotEmpty) _append(result.completionWarning);
      if (result.duplicate) {
        _append('已经处理过该接管包，未重复替换当前资料。');
      } else {
        try {
          await android.suspendOverlayForStandby();
        } catch (_) {}
        _append('状态已导入，本机保持待机。确认源设备已下线后可手动接管。', kind: _LogKind.success);
      }
      return result;
    } finally {
      // A successful import already replaced the token inside the commit.
      await db.releaseTransferFreeze(token);
    }
  }

  Future<void> _forceTakeover() async {
    if (busy) return;
    setState(() => busy = true);
    try {
      final generation = await DeviceTakeover(db).confirmAndActivate(context,
          warn: (message) => _append(message));
      if (generation != null) {
        _append('已手动接管，本机现在是第 $generation 代 Active Brain。请勿再使用已复制的旧接管包。');
      }
    } catch (e) {
      _append('手动接管失败：$e');
    } finally {
      if (mounted) setState(() => busy = false);
      await _restoreStandbyUiState();
    }
  }

  Future<void> _standbyServices() async {
    await _syncRemindersSafely();
    try {
      await android.suspendOverlayForStandby();
    } catch (_) {
      _append('本机已待机，请检查悬浮窗是否已暂停。');
    }
  }

  Future<void> _reviewInterruptedExport() async {
    final pending = _interrupted;
    if (pending == null || busy) return;
    setState(() => busy = true);
    try {
      final stay = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (context) => AlertDialog(
          title: const Text('上次接管包可能已经保存'),
          content: const SingleChildScrollView(child: Text(
            '如果已在其他设备使用接管包，或无法确认，请让本机待机。\n\n'
            '只有确认其他设备均已下线、没有使用该包时，才继续使用本机。此操作会更新本机代次，无法撤销其他设备上的离线副本，请勿再使用旧包。',
          )),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context), child: const Text('暂不处理')),
            TextButton(onPressed: () => Navigator.pop(context, true), child: const Text('已确认仅本机运行')),
            FilledButton(onPressed: () => Navigator.pop(context, false), child: const Text('让本机待机')),
          ],
        ),
      );
      if (stay == null) return;
      await db.resolveInterruptedExport(pending, stayOnThisDevice: stay);
      if (stay) {
        await SnapshotRestoreCoordinator.resumeLocalQq(db);
        await _syncRemindersSafely();
        try {
          await android.reconcileOverlayAfterTakeover();
        } catch (_) {}
        _append('本机已恢复运行，请勿再使用上次的接管包。');
      } else {
        await _standbyServices();
        _append('本机已待机。');
      }
    } catch (e) {
      _append('处理接管状态失败：$e', kind: _LogKind.failure);
    } finally {
      if (mounted) setState(() => busy = false);
      await _restoreStandbyUiState();
    }
  }

  Future<String?> _askPassphrase({
    required bool confirm,
  }) async {
    if (!mounted) return null;
    final first = TextEditingController();
    final second = TextEditingController();
    String? error;
    final result = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: Text(
            confirm
                ? '设置手动接管口令'
                : '输入手动接管口令',
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: first,
                obscureText: true,
                autofocus: true,
                decoration: const InputDecoration(
                  labelText: '口令（至少 8 个字符）',
                ),
              ),
              if (confirm) ...[
                const SizedBox(height: 10),
                TextField(
                  controller: second,
                  obscureText: true,
                  decoration: const InputDecoration(labelText: '再次输入口令'),
                ),
              ],
              if (error != null) ...[
                const SizedBox(height: 8),
                Text(error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
              ],
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () {
                final value = first.text;
                if (value.length < 8 || value.length > 128) {
                  setDialogState(() => error = '口令长度需要 8–128 个字符。');
                  return;
                }
                if (confirm && value != second.text) {
                  setDialogState(() => error = '两次口令不一致。');
                  return;
                }
                Navigator.pop(dialogContext, value);
              },
              child: const Text('继续'),
            ),
          ],
        ),
      ),
    );
    first.dispose();
    second.dispose();
    return result;
  }

  Future<void> _manualExport() async {
    if (busy) return;
    final passphrase = await _askPassphrase(confirm: true);
    if (passphrase == null || !mounted) return;
    setState(() => busy = true);
    SnapshotBundle? bundle;
    String? token;
    var saving = false;
    try {
      final freeze = await db.acquireTransferFreeze(purpose: 'manual_export');
      token = freeze;
      await _waitForStateWriters();
      if (!await db.ownsTransferFreeze(freeze)) throw StateError('接管状态已变化。');
      bundle = await snapshots.exportBundle();
      final id = bundle.metadata.snapshotId;
      if (await File(bundle.filePath).length() > _maxManualBytes) {
        throw StateError('接管包超过 512 MiB，请改用「保存完整存档」。');
      }
      if (!mounted) {
        await db.cancelPreparedTransferSnapshot(id);
        return;
      }
      if (!await db.markManualExportSaving(freeze, id)) throw StateError('接管状态已变化。');
      saving = true;
      final saved = await android.saveManualSnapshot(
        sourcePath: bundle.filePath,
        passphrase: passphrase,
        suggestedName: 'ai_companion_gen_${bundle.metadata.sourceGeneration}.aicomp',
      );
      if (!saved) {
        if (!await db.cancelPreparedTransferSnapshot(id, pickerOwner: freeze)) {
          throw StateError('本机转移状态已变化。');
        }
        _append('已取消保存手动接管包，本机继续运行。');
        return;
      }
      await db.pauseAfterManualTransferExport(
        snapshotId: id,
        lineageId: bundle.metadata.lineageId,
        generation: bundle.metadata.sourceGeneration,
        pickerOwner: freeze,
      );
      await _standbyServices();
      _append('加密手动接管包已保存，本机已进入待机。请将 .aicomp 文件传到目标设备后再导入。',
          kind: _LogKind.success);
    } catch (e) {
      final beforeWrite = e is PlatformException && e.code == 'manual_snapshot_no_space_before_write';
      if (bundle != null && token != null) {
        if (saving && !beforeWrite) {
          // A write could have succeeded without a callback. Never unlock on
          // navigation, a platform exception or an ambiguous late result.
          await db.markManualExportUnknown(token, bundle.metadata.snapshotId);
          _append('无法确认接管包是否已保存，请先核对接管状态。', kind: _LogKind.failure);
          return;
        }
        await db.cancelPreparedTransferSnapshot(bundle.metadata.snapshotId, pickerOwner: token);
      }
      _append(beforeWrite ? '保存位置空间不足，尚未写入接管包。' : '手动导出失败：$e', kind: _LogKind.failure);
    } finally {
      try {
        if (token != null) await db.releaseTransferFreeze(token);
        if (bundle != null) await _deleteCachePath(bundle.filePath);
      } finally {
        if (mounted) setState(() => busy = false);
        await _restoreStandbyUiState();
      }
    }
  }

  Future<void> _manualImport() async {
    final passphrase = await _askPassphrase(confirm: false);
    if (passphrase == null || !mounted) return;
    setState(() => busy = true);
    String? decryptedPath;
    try {
      decryptedPath = await android.openManualSnapshot(passphrase: passphrase);
      if (decryptedPath == null) {
        _append('已取消选择手动接管包。');
        return;
      }
      final result = await _importPath(
        decryptedPath,
        allowLegacy: true,
      );
      if (result != null && result.imported) {
        _append('加密包与内部状态 SHA-256 校验通过。');
      }
    } catch (e) {
      _append('手动导入未完成：$e', kind: _LogKind.failure);
    } finally {
      if (decryptedPath != null) await _deleteCachePath(decryptedPath);
      if (mounted) setState(() => busy = false);
      await _restoreStandbyUiState();
    }
  }

  String _mediaRestoreSummary(SnapshotMetadata metadata) {
    final total = metadata.externalImageCount;
    final missing = metadata.unresolvedImageCount;
    final previous = metadata.previewOnlyCount - missing;
    return [
      if (metadata.bundledSongCount > 0)
        '存档包含 ${metadata.bundledSongCount} 首录音。',
      if (total > 0 && missing == 0) '轻量备份中的 $total 张预览图都已找到原图。',
      if (missing > 0) '轻量备份中的 $total 张预览图有 $missing 张未找到原图，目前只能保留预览。',
      if (previous > 0) '有 $previous 张图在保存这份备份前就已缺少原图。',
      if (missing > 0 || previous > 0)
        '如有原图片库，请在「图片库与歌曲库」重新授权原目录。恢复后也可手动核对并找回原图。',
    ].join('\n');
  }

  Future<bool> _confirmBackupRestore(SnapshotMetadata metadata) async {
    if (!mounted) return false;
    final local = await db.transferStateIdentity();
    final sameInstallation = metadata.sourceDeviceId == local.deviceId;
    if (!mounted) return false;
    final media = _mediaRestoreSummary(metadata);
    return await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (context) => AlertDialog(
            scrollable: true,
            title: const Text('恢复这份备份？'),
            content: Text(
              '继续会用备份里的聊天、记忆、联网记录、浏览器和私人相册完整替换本机当前关系数据。'
              '\n\n${sameInstallation ? '这是本机创建的备份；恢复成功后本机仍是当前主设备，可以继续正常使用。' : '这份备份来自另一台设备；恢复后本机先保持待机，确认原设备已停用后才能手动接管。'}'
              '\n\n当前本机数据不会与备份自动合并。'
              '${media.isEmpty ? '' : '\n\n$media'}'
              '${metadata.missingMediaWarning.isEmpty ? '' : '\n\n${metadata.missingMediaWarning}'}',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('确认完整替换'),
              ),
            ],
          ),
        ) ??
        false;
  }

  Future<void> _openLibrary() async {
    if (busy || _ordinaryUnavailable) return;
    final choice = await showModalBottomSheet<_Library>(
      context: context,
      showDragHandle: true,
      builder: (sheet) => SafeArea(
        top: false,
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.only(bottom: 12),
          children: [
            ListTile(
              leading: const Icon(Icons.photo_library_outlined),
              title: const Text('图片库'),
              subtitle: const Text('Download/小鲸鱼图片库/'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.pop(sheet, _Library.images),
            ),
            ListTile(
              leading: const Icon(Icons.library_music_outlined),
              title: const Text('本地歌曲库'),
              subtitle: const Text('Download/小鲸鱼歌曲库/'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.pop(sheet, _Library.songs),
            ),
            const Padding(
              padding: EdgeInsets.fromLTRB(20, 12, 20, 0),
              child: Text('换机或重装后使用轻量备份，请先按原目录和文件名放回两库，分别授权，再恢复备份。'),
            ),
          ],
        ),
      ),
    );
    if (choice == null || !mounted || busy || _ordinaryUnavailable) return;
    await Navigator.of(context).push<void>(MaterialPageRoute<void>(
      builder: (_) => choice == _Library.images
          ? GeneratedLibraryPage(library: GeneratedImageLibrary(db))
          : SongLibraryPage(service: SingingService.instance),
    ));
  }

  Future<void> _backupExport() => _saveBackup(lightweight: false);

  Future<void> _saveBackup({required bool lightweight}) async {
    if (busy) return;
    setState(() => busy = true);
    _progress('准备备份');
    SnapshotBundle? bundle;
    String? freezeToken;
    try {
      if (!await _restoreStandbyUiState(requireActive: true)) return;
      if (widget.database == null) await SharedVideoTask.instance.initialize();
      await SnapshotCacheJanitor.clean();
      _progress('等待后台写入结束');
      _append('正在检查歌曲制作和后台写入状态…');
      final acquiredFreeze =
          await db.acquireTransferFreeze(purpose: 'backup_export');
      freezeToken = acquiredFreeze;
      await _waitForStateWriters();
      if (!await db.ownsTransferFreeze(acquiredFreeze)) {
        throw StateError('备份冻结所有权已变化，已拒绝导出不一致状态。');
      }
      _progress('生成备份文件');
      _append('正在整理聊天、记忆与媒体并生成备份文件…');
      bundle = await snapshots.exportBackupBundle(lightweight: lightweight);
      if (!bundle.metadata.isBackup) {
        throw const FormatException('新备份没有通过内部完整性检查。');
      }
      // Export already hashes every source entry while constructing the ZIP.
      // Android performs the independent portable-ZIP and copy/hash check
      // after the picker. Avoid a redundant full extract/hash pass here: on a
      // large relationship state it delayed the picker without adding a new
      // integrity boundary.
      await db.releaseTransferFreeze(acquiredFreeze);
      freezeToken = null;
      _progress('选择保存位置并校验备份');
      _append('备份已经生成，正在打开系统保存位置…');
      final now = DateTime.now().toUtc();
      final stamp = now.toIso8601String().replaceAll(':', '-').split('.').first;
      final saved = await android.savePlainBackup(
        sourcePath: bundle.filePath,
        suggestedName: lightweight
            ? 'AI_Companion_Backup_Light_$stamp.aibackup'
            : 'AI_Companion_Backup_$stamp.aibackup',
      );
      if (saved == null || saved['saved'] != true) {
        _append('已取消保存备份，本机仍可继续使用。');
        return;
      }
      if (saved['verified'] != true || saved['zipVerified'] != true) {
        throw const FormatException('保存后的备份文件没有通过自动核对。');
      }
      final bytes = (saved['bytes'] as num?)?.toInt() ?? 0;
      final report = backupMediaSummary(bundle.metadata);
      final kind = lightweight ? '轻量备份' : '完整存档';
      _append(
        '${kind}已保存，文件校验通过（${(bytes / (1024 * 1024)).toStringAsFixed(1)} MiB）。'
        '${report.details.isEmpty ? '' : '\n${report.details}'}',
        kind: _LogKind.success,
      );
      if (report.warning.isNotEmpty) _append(report.warning, kind: _LogKind.failure);
    } on BackupSongInProgress catch (e) {
      _append(e.toString());
    } catch (e) {
      _append('保存备份失败：$e。', kind: _LogKind.failure);
    } finally {
      try {
        try {
          if (bundle != null) await _deleteCachePath(bundle.filePath);
        } finally {
          if (freezeToken != null) await db.releaseTransferFreeze(freezeToken);
        }
      } catch (error) {
        _append('备份收尾未完成 $error', kind: _LogKind.failure);
      } finally {
        if (mounted) setState(() { busy = false; _restoreStatus = ''; });
      }
    }
  }

  Future<void> _exportCheckPack() async {
    setState(() => busy = true);
    try {
      final saved = await CheckPackExport(db).save(includeIsland: includeIslandSummary);
      _append(saved ? '精简检查包已保存，包含近期记录和图片索引。' : '已取消保存检查包。',
          kind: saved ? _LogKind.success : _LogKind.info);
    } on FormatException catch (error) {
      _append('检查包导出失败：${error.message}', kind: _LogKind.failure);
    } catch (_) {
      _append('检查包导出失败，请稍后重试。', kind: _LogKind.failure);
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _backupImport() => _restoreBackupFromPicker(
        picker: android.openPlainBackup,
        cancelMessage: '已取消选择备份文件。',
      );

  Future<void> _legacyBackupImport() => _restoreBackupFromPicker(
        picker: android.openMultipartBackup,
        cancelMessage: '已取消选择旧版备份文件夹。',
      );

  Future<void> _restoreBackupFromPicker({
    required Future<Map<String, Object?>?> Function({String? traceId}) picker,
    required String cancelMessage,
  }) async {
    setState(() => busy = true);
    final attempt = const Uuid().v4();
    var outcome = 'failed';
    void showStage(String code) {
      _progress(backupRestoreStages[code] ?? '正在恢复');
    }
    Future<void> stage(String code) async {
      showStage(code);
      await android.backupRestoreStage(attempt, code);
    }
    final copying = android.backupCopy.where((id) => id == attempt).listen((_) => showStage('copy'));
    String? restoredPath;
    String? freezeToken;
    try {
      if (!await _restoreStandbyUiState(requireActive: true)) {
        outcome = 'canceled';
        return;
      }
      await stage('prepare');
      await SnapshotCacheJanitor.clean();
      await stage('picker');
      final opened = await picker(traceId: attempt);
      restoredPath = opened?['filePath'] as String?;
      if (restoredPath == null) {
        outcome = 'canceled';
        _append(cancelMessage);
        return;
      }
      if (!await _restoreStandbyUiState(requireActive: true)) {
        outcome = 'canceled';
        return;
      }
      await stage('validate');
      final result = await snapshots.restoreBackupBundle(
        restoredPath,
        reviewLocalFiles: _reviewLocalFiles,
        allowLineageReplacement: true,
        onStage: stage,
        confirmRestore: (metadata) async {
          await stage('confirm');
          if (!await _confirmBackupRestore(metadata)) return false;
          if (!await _confirmLineageReplacement(metadata)) return false;
          await stage('freeze');
          final acquiredFreeze =
              await db.acquireTransferFreeze(purpose: 'backup_restore');
          freezeToken = acquiredFreeze;
          await stage('writers');
          await _waitForStateWriters(onBlocked: (key) =>
            android.backupRestoreStage(attempt, 'writers', writer: key));
          if (!await db.ownsTransferFreeze(acquiredFreeze)) {
            throw StateError('恢复冻结所有权已变化，已拒绝替换本机状态。');
          }
          return true;
        },
      );
      if (result == null) {
        outcome = 'canceled';
        if (freezeToken != null) {
          await db.releaseTransferFreeze(freezeToken!);
          freezeToken = null;
        }
        _append('已取消恢复，不改变本机数据。');
        return;
      }
      if (result.recoveryPending) {
        outcome = 'recovery_pending';
        _append(result.completionWarning, kind: _LogKind.failure);
        return;
      }
      if (result.metadata.missingMediaWarning.isNotEmpty) _append(result.metadata.missingMediaWarning);
      final mediaStatus = _mediaRestoreSummary(result.metadata);
      if (mediaStatus.isNotEmpty) _append(mediaStatus);
      if (result.completionWarning.isNotEmpty) _append(result.completionWarning);
      if (result.requiresManualTakeover) {
        try { await android.suspendOverlayForStandby(); } catch (_) {}
        if (mounted) setState(() => importedStandby = true);
        _append('备份已恢复并通过校验。这是另一台设备的备份，本机先保持待机；确认原设备已停用后再手动接管。', kind: _LogKind.success);
      } else {
        await stage('sync');
        try {
          await android.reconcileOverlayAfterTakeover();
        } catch (_) {}
        if (mounted) setState(() => importedStandby = false);
        _append('备份已恢复并通过校验。本机仍是当前主设备，可以继续正常使用。', kind: _LogKind.success);
      }
      outcome = 'success';
    } catch (e) {
      _append('恢复备份未完成：$e', kind: _LogKind.failure);
    } finally {
      try {
        if (outcome == 'success') await stage('cleanup');
        try {
          if (restoredPath != null) await _deleteCachePath(restoredPath);
        } finally {
          if (outcome == 'success') await stage('release');
          if (freezeToken != null) await db.releaseTransferFreeze(freezeToken!);
        }
      } catch (e) {
        outcome = 'failed';
        _append('恢复收尾未完成：$e', kind: _LogKind.failure);
      } finally {
        await android.backupRestoreStage(attempt, outcome);
        await copying.cancel();
        if (mounted) {
          setState(() {
            busy = false;
            _restoreStatus = '';
            _history = _recentAttempts();
          });
        }
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Text('备份与恢复', style: Theme.of(context).textTheme.headlineSmall),
        _TransferProgress(key: ValueKey(_restoreStatus), label: _restoreStatus),
        if (_interrupted != null) ...[
          const SizedBox(height: 10),
          const Text('上一次加密导出没有确认结果。请先检查其他设备是否已使用接管包。'),
          OutlinedButton.icon(
            onPressed: busy ? null : _reviewInterruptedExport,
            icon: const Icon(Icons.sync_problem),
            label: const Text('处理上次接管'),
          ),
        ] else if (importedStandby) ...[
          const Text('本机正在待机。请先确认另一台设备已下线，接管后再保存或恢复普通备份。'),
          const SizedBox(height: 10),
          OutlinedButton.icon(
            onPressed: busy ? null : _forceTakeover,
            icon: const Icon(Icons.power_settings_new),
            label: const Text('确认另一台已下线，手动接管本机'),
          ),
        ] else if (_pendingImport) ...[
          const Text('仍有未完成的接管。请在“设备与数据”主动下线，再回此处确认接管。'),
        ],
        const SizedBox(height: 22),
        const Divider(),
        const SizedBox(height: 10),
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text('备份', style: Theme.of(context).textTheme.titleMedium),
            TextButton.icon(
              onPressed: busy || _ordinaryUnavailable ? null : _openLibrary,
              icon: const Icon(Icons.photo_library_outlined, size: 18),
              label: const Text('图片库与歌曲库'),
            ),
          ],
        ),
        const SizedBox(height: 4),
        const Text('备份会自动校验，包含私人记录。轻量备份依赖本地两库找回部分原图和歌曲录音。完整存档包含可用的原图和录音，适合另存到电脑。'),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: OutlinedButton.icon(
                onPressed: busy || _ordinaryUnavailable
                    ? null : () => _saveBackup(lightweight: true),
                icon: const Icon(Icons.save_alt),
                label: const Text('轻量备份'),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: OutlinedButton.icon(
                onPressed: busy || _ordinaryUnavailable ? null : _backupImport,
                icon: const Icon(Icons.restore),
                label: const Text('恢复备份'),
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        OutlinedButton.icon(
          onPressed: busy || _ordinaryUnavailable ? null : _backupExport,
          icon: const Icon(Icons.inventory_2_outlined),
          label: const Text('保存完整存档'),
        ),
        const SizedBox(height: 12),
        if (_log.isNotEmpty)
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.surfaceContainer,
              borderRadius: BorderRadius.circular(18),
              border: Border.all(color: Theme.of(context).dividerColor),
            ),
            child: SelectableText.rich(
              TextSpan(children: [
                for (final (index, entry) in _log.indexed)
                  TextSpan(
                    text: index == 0 ? entry.text : '\n${entry.text}',
                    style: switch (entry.kind) {
                      _LogKind.success => TextStyle(color: Theme.of(context).colorScheme.primary),
                      _LogKind.failure => TextStyle(color: Theme.of(context).colorScheme.error),
                      _LogKind.info => null,
                    },
                  ),
              ]),
            ),
          ),
        FutureBuilder<List<Map<String, Object>>>(
          future: _history,
          builder: (context, snapshot) {
            final recent = snapshot.data;
            if (recent == null || recent.isEmpty || busy) {
              return const SizedBox.shrink();
            }
            return ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: const Text('最近恢复记录'),
              children: [
                for (final item in recent.reversed)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(_attemptTitle(item)),
                    subtitle: Text(_attemptDetail(item)),
                  ),
              ],
            );
          },
        ),
        const Divider(height: 28),
        Align(
          alignment: Alignment.centerLeft,
          child: OutlinedButton.icon(
            onPressed: busy ? null : _exportCheckPack,
            icon: const Icon(Icons.description_outlined),
            label: const Text('导出精简检查包'),
          ),
        ),
        ExpansionTile(
          tilePadding: EdgeInsets.zero,
          title: const Text('含私人记忆和近期聊天，分享前请确认。'),
          children: const [
            Padding(
              padding: EdgeInsets.only(bottom: 12),
              child: Text('还包括近期召回、日记、相册索引和最近三次恢复的阶段与耗时。不含媒体原文件，不能用来读档。'),
            ),
          ],
        ),
        CheckboxListTile(
          value: includeIslandSummary,
          onChanged: busy ? null : (v) => setState(() => includeIslandSummary = v ?? false),
          contentPadding: EdgeInsets.zero,
          title: const Text('附上鱼缸岛脱敏摘要'),
          subtitle: const Text('仅含最近 30 条行动的时间、类别和结果。'),
        ),
        const Divider(height: 28),
        ExpansionTile(
          tilePadding: EdgeInsets.zero,
          title: const Text('旧版备份与换机'),
          expandedAlignment: Alignment.centerLeft,
          expandedCrossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextButton.icon(
              onPressed: busy || _ordinaryUnavailable ? null : _legacyBackupImport,
              icon: const Icon(Icons.folder_open),
              label: const Text('恢复旧版文件夹备份'),
            ),
            const SizedBox(height: 8),
            const Text('导出加密接管包后本机会进入待机。请在旧设备停用后再接管。'),
            const SizedBox(height: 10),
            Wrap(
              spacing: 10,
              runSpacing: 8,
              children: [
                OutlinedButton.icon(
                  onPressed: busy || _ordinaryUnavailable ? null : _manualExport,
                  icon: const Icon(Icons.phonelink_erase),
                  label: const Text('导出加密接管包'),
                ),
                OutlinedButton.icon(
                  onPressed: busy || _interrupted != null || _pendingImport ? null : _manualImport,
                  icon: const Icon(Icons.phonelink_setup),
                  label: const Text('打开加密接管包'),
                ),
              ],
            ),
          ],
        ),
      ],
    );
  }

  String _attemptTitle(Map<String, Object> item) {
    final result = backupRestoreOutcomes[item['status']]!;
    final time = item['startedAt'];
    if (time is! int || time > 8640000000000000) return result;
    final at = DateTime.fromMillisecondsSinceEpoch(time);
    final clock = TimeOfDay.fromDateTime(at).format(context);
    return '${at.month} 月 ${at.day} 日  $clock · $result';
  }

  String _attemptDetail(Map<String, Object> item) {
    final stage = backupRestoreStages[item['stage']]!;
    final total = item['totalMs'];
    final minimum = item['atLeastMs'];
    if (total is int) {
      final duration = '共 ${(total / 1000).toStringAsFixed(1)} 秒';
      return item['status'] == 'success' ? duration : '$stage · $duration';
    }
    final detail = minimum is int && minimum > 0
        ? ' · 该步骤至少 ${minimum ~/ 1000} 秒' : '';
    return '最后记录为「$stage」$detail';
  }
}

class _TransferProgress extends StatefulWidget {
  const _TransferProgress({required super.key, required this.label});
  final String label;

  @override
  State<_TransferProgress> createState() => _TransferProgressState();
}

class _TransferProgressState extends State<_TransferProgress> {
  final _clock = Stopwatch();
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    if (widget.label.isEmpty) return;
    _clock.start();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));
  }

  @override
  void dispose() {
    _timer?.cancel();
    _clock.stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final active = widget.label.isNotEmpty;
    // Keep a single text line at the user's font scale even between stages.
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Flexible(
              child: Text(
                active ? widget.label : '　',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (active) Text(' · ${_clock.elapsed.inSeconds} 秒'),
          ],
        ),
        const SizedBox(height: 8),
        SizedBox(
          height: 4,
          child: active ? const LinearProgressIndicator() : null,
        ),
      ],
    );
  }
}
