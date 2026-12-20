import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../widgets/caicai_live2d_stage.dart';
import '../stickers/sticker_pack_storage.dart';
import '../stickers/collected_sticker_storage.dart';
import 'secure_config.dart';
import 'snapshot_directory_swap.dart';

class NativePortableSnapshot {
  const NativePortableSnapshot(
    this.token,
    this.live2dDirectory,
    this.preferences, {
    this.localRecoveryState = const {},
  });
  final String token;
  final Directory? live2dDirectory;
  final Map<String, dynamic> preferences;
  final Map<String, dynamic> localRecoveryState;
}

abstract class NativePortableBackend {
  Future<NativePortableSnapshot> begin({bool exporting = false});
  Future<void> validateModels(
    NativePortableSnapshot snapshot,
    Directory directory,
  );
  Future<void> validatePreferences(Map<String, dynamic> preferences);
  Future<void> apply(
    NativePortableSnapshot snapshot,
    Map<String, dynamic> preferences, {
    bool restoreModels = true,
  });
  Future<void> finish(NativePortableSnapshot snapshot, {required bool commit});

  Future<void> recoverPreferences(
    Map<String, dynamic> preferences,
    Map<String, dynamic> localState, {
    required bool restoreModels,
    required bool committed,
  }) async {
    final snapshot = await begin();
    try {
      await apply(snapshot, preferences, restoreModels: restoreModels);
    } finally {
      await finish(snapshot, commit: true);
    }
  }
}

class AndroidPortableBackend extends NativePortableBackend {
  static const _channel = MethodChannel('ai_companion/caicai_live2d');
  final Set<String> _reloadAfterFinish = {};
  @override
  Future<NativePortableSnapshot> begin({bool exporting = false}) async {
    final raw = await _channel.invokeMapMethod<String, dynamic>(
      'portableBegin',
      {'exporting': exporting},
    );
    if (raw == null ||
        raw['token'] is! String ||
        raw['live2dDirectory'] is! String ||
        raw['preferences'] is! Map) {
      throw const FormatException('无法完整读取 Live2D 与本机显示设置');
    }
    return NativePortableSnapshot(
      raw['token'],
      Directory(raw['live2dDirectory']),
      Map<String, dynamic>.from(raw['preferences']),
      localRecoveryState: Map<String, dynamic>.from(raw['recoveryState'] as Map? ?? {}),
    );
  }

  @override
  Future<void> recoverPreferences(
    Map<String, dynamic> preferences,
    Map<String, dynamic> localState, {
    required bool restoreModels,
    required bool committed,
  }) => const MethodChannel('ai_companion/system').invokeMethod<void>(
    'recoverPortablePreferences', {
      'preferences': preferences,
      'localState': localState,
      'restoreModels': restoreModels,
      'committed': committed,
    },
  );

  @override
  Future<void> validateModels(
    NativePortableSnapshot snapshot,
    Directory directory,
  ) => _channel.invokeMethod<void>('portableValidate', {
    'token': snapshot.token,
    'directory': directory.path,
  });
  @override
  Future<void> validatePreferences(Map<String, dynamic> preferences) =>
      _channel.invokeMethod<void>('portableValidatePreferences', {
        'preferences': preferences,
      });
  @override
  Future<void> apply(
    NativePortableSnapshot snapshot,
    Map<String, dynamic> preferences, {
    bool restoreModels = true,
  }) async {
    // Mark before awaiting: a native apply may release the renderer and then
    // fail partway through. Its rollback must also recreate the stage.
    // Settings-only restores keep the native view and hot-apply final preferences.
    if (restoreModels) _reloadAfterFinish.add(snapshot.token);
    await _channel.invokeMethod<void>('portableApply', {
      'token': snapshot.token,
      'preferences': preferences,
      'restoreModels': restoreModels,
    });
  }
  @override
  Future<void> finish(
    NativePortableSnapshot snapshot, {
    required bool commit,
  }) async {
    var profileChanged=false;
    try {
      final state=await _channel.invokeMapMethod<String, Object?>('portableFinish', {
        'token': snapshot.token,
        'commit': commit,
      });
      if(state!=null) profileChanged=CaicaiLive2DService.acceptProfile(state);
    } finally {
      // Read-only export/validation does not change the installed model.
      // Model restores (including partial failure/rollback) do need a reload.
      if (_reloadAfterFinish.remove(snapshot.token)) {
        CaicaiLive2DService.revision.value++;
      }
      else if(profileChanged) { CaicaiLive2DService.revision.value++; }
    }
  }
}

class _NoNativeBackend extends NativePortableBackend {
  @override
  Future<NativePortableSnapshot> begin({bool exporting = false}) async =>
      const NativePortableSnapshot('', null, {
        'caicai_stage': {},
        'overlay_state': {},
        'companion_runtime': {},
      });
  @override
  Future<void> validateModels(
    NativePortableSnapshot snapshot,
    Directory directory,
  ) async {
    if (await directory.exists() && !(await directory.list().isEmpty)) {
      throw const FormatException('此平台不能恢复 Live2D 模型文件');
    }
  }

  @override
  Future<void> validatePreferences(Map<String, dynamic> preferences) async {}
  @override
  Future<void> apply(
    NativePortableSnapshot snapshot,
    Map<String, dynamic> preferences, {
    bool restoreModels = true,
  }) async {}
  @override
  Future<void> finish(
    NativePortableSnapshot snapshot, {
    required bool commit,
  }) async {}
}

class PortableExport {
  const PortableExport(this.state, this.hashes, this.bytes);
  final Map<String, dynamic> state;
  final Map<String, String> hashes;
  final int bytes;
}

/// Resource-bearing archives predate external installations. A restore can
/// fill vacant slots, but it never has permission to replace a local install.
enum LegacyResourceMode { keepDevice, addMissing }

typedef LegacyResourcePreview = ({
  bool hasModel,
  bool canAddModel,
  int missingPacks,
  int existingPacks,
});

/// Exports native preferences and non-secret configuration. Externally imported
/// model/sticker files remain local; legacy resource-bearing packages can restore.
class PortableCompanionStorage {
  PortableCompanionStorage({
    NativePortableBackend? native,
    SecureConfig? secure,
    Directory? stickerDirectory,
    StickerPackStorage? stickers,
  }) : native =
           native ??
           (Platform.isAndroid ? AndroidPortableBackend() : _NoNativeBackend()),
       secure = secure ?? (Platform.isAndroid ? SecureConfig.instance : null),
       stickerDirectory = stickerDirectory,
       stickers = stickers ?? StickerPackStorage();
  final NativePortableBackend native;
  final SecureConfig? secure;
  final Directory? stickerDirectory;
  final StickerPackStorage stickers;
  Future<Directory> get stickerRoot async =>
      stickerDirectory ??
      Directory(
        p.join((await getApplicationSupportDirectory()).path, 'sticker_packs'),
      );

  static String safePath(String value) {
    final segments = value.split('/');
    if (value.isEmpty ||
        value.contains('\\') ||
        value.startsWith('/') ||
        segments.any(
          (part) =>
              part.isEmpty ||
              part == '.' ||
              part == '..' ||
              part.contains(':') ||
              part.contains('\u0000'),
        )) {
      throw const FormatException('可迁移文件路径不安全');
    }
    return value;
  }

  static String archivePath(String value) {
    final safe = safePath(value);
    if (!safe.startsWith('live2d/') && !safe.startsWith('stickers/')) {
      throw const FormatException('状态包包含未知的可迁移文件');
    }
    return safe;
  }

  Future<PortableExport> exportTo(
    Directory directory,
    NativePortableSnapshot snapshot,
  ) async {
    final paths = <String, List<String>>{'live2d': [], 'stickers': []};
    final localOnly = <String>{};
    final config = secure == null
        ? {for (final key in SecureConfig.portableKeys) key: null}
        : await secure!.exportPortableSettings(localOnly: localOnly);
    return PortableExport(
      {
        'version': 2,
        'resource_files': 'external',
        'secure_config': config,
        if (localOnly.isNotEmpty) 'local_only_endpoints': localOnly.toList(),
        'native_preferences': snapshot.preferences,
        'file_paths': paths,
      },const <String,String>{},0,
    );
  }

  static Map<String, dynamic> validateState(Object? raw) {
    if (raw is! Map ||
        !const [1, 2, 3].contains(raw['version']) ||
        raw['native_preferences'] is! Map ||
        raw['file_paths'] is! Map) {
      throw const FormatException('状态包缺少可迁移配置');
    }
    SecureConfig.validatePortableSettings(raw['secure_config']);
    SecureConfig.localOnlyEndpoints(raw);
    final paths = raw['file_paths'] as Map;
    if (paths.length != 2 ||
        paths['live2d'] is! List ||
        paths['stickers'] is! List) {
      throw const FormatException('状态包可迁移文件清单不完整');
    }
    for (final domain in ['live2d', 'stickers']) {
      final values = paths[domain] as List;
      if (raw['version'] == 2 &&
          (raw['resource_files'] != 'external' || values.isNotEmpty)) {
        throw const FormatException('仅设置存档不能包含外部模型或表情包文件');
      }
      if(raw['version']==3 && (raw['resource_files']!='external_with_collection' ||
          (domain=='live2d' && values.isNotEmpty) ||
          (domain=='stickers' && values.any((item)=>item is! String ||
            !item.startsWith('${CollectedStickerStorage.packId}/') ||
            !(item=='${CollectedStickerStorage.packId}/manifest.json' ||
              item=='${CollectedStickerStorage.packId}/index.db' ||
              RegExp(r'^companion-collected-v1/memes/[a-f0-9]{64}\.(png|jpg|gif|webp)$').hasMatch(item)))))) {
        throw const FormatException('收集表情存档不能包含外部图库或模型');
      }
      if (values.any((item) => item is! String) ||
          values.toSet().length != values.length) {
        throw const FormatException('状态包可迁移文件清单格式无效');
      }
      for (final item in values) {
        safePath(item);
      }
    }
    return Map<String, dynamic>.from(raw);
  }

  static bool includesResourceFiles(Map<String, dynamic> state) =>
      state['version'] == 1;

  static Future<void> validatePayload({
    required Directory root,
    required Object? state,
    required Object? rawHashes,
    required Object? declaredBytes,
    required int observedBytes,
  }) async {
    final config = validateState(state);
    if (rawHashes is! Map) throw const FormatException('状态包缺少可迁移文件校验清单');
    final expected = <String>{
      for (final domain in ['live2d', 'stickers'])
        for (final path in config['file_paths'][domain]) '$domain/$path',
    };
    if (rawHashes.keys.toSet().length != expected.length ||
        !rawHashes.keys.toSet().containsAll(expected)) {
      throw const FormatException('可迁移文件清单与配置不一致');
    }
    final observed = <String>{};
    var bytes = 0;
    if (await root.exists()) {
      await for (final entity in root.list(
        recursive: true,
        followLinks: false,
      )) {
        if (entity is Link) throw const FormatException('可迁移文件不能包含符号链接');
        if (entity is! File) continue;
        final relative = archivePath(
          p.relative(entity.path, from: root.path).replaceAll('\\', '/'),
        );
        observed.add(relative);
        bytes += await entity.length();
        final digest = rawHashes[relative];
        if (digest is! String ||
            !RegExp(r'^[0-9a-f]{64}$').hasMatch(digest) ||
            (await sha256.bind(entity.openRead()).first).toString() != digest) {
          throw const FormatException('可迁移文件 SHA-256 校验失败');
        }
      }
    }
    if (observed.length != expected.length ||
        !observed.containsAll(expected) ||
        bytes != observedBytes ||
        declaredBytes != bytes) {
      throw const FormatException('可迁移文件缺失或总大小不一致');
    }
  }

  static Future<bool> _vacant(Directory target) async {
    final type = await FileSystemEntity.type(target.path, followLinks: false);
    return type == FileSystemEntityType.notFound ||
        (type == FileSystemEntityType.directory && await target.list().isEmpty);
  }

  static Map<String, List<String>> _legacyPacks(Map<String, dynamic> state) {
    final packs = <String, List<String>>{};
    for (final path in (state['file_paths']['stickers'] as List).cast<String>()) {
      final id = path.split('/').first;
      if (id == CollectedStickerStorage.packId) continue;
      if (!path.contains('/') || !RegExp(r'^[a-z0-9][a-z0-9._-]{0,63}$').hasMatch(id)) {
        throw const FormatException('旧备份中的表情包目录无效');
      }
      (packs[id] ??= []).add(path.substring(id.length + 1));
    }
    return packs;
  }

  /// Inspect file presence only. Re-check under both locks at installation.
  Future<LegacyResourcePreview?> previewLegacyResources(Object? raw) async {
    if (raw is! Map || raw['version'] != 1) return null;
    final state = validateState(raw);
    final packs = _legacyPacks(state);
    final hasModel = (state['file_paths']['live2d'] as List).isNotEmpty;
    var canAdd = false;
    if (hasModel) {
      final snapshot = await native.begin(exporting: true);
      try {
        final directory = snapshot.live2dDirectory;
        canAdd = directory != null && await _vacant(directory);
      } finally {
        await native.finish(snapshot, commit: true);
      }
    }
    var missing = 0;
    final local = await stickerRoot;
    for (final id in packs.keys) {
      if (await _vacant(Directory(p.join(local.path, id)))) missing++;
    }
    return (hasModel: hasModel, canAddModel: canAdd,
        missingPacks: missing, existingPacks: packs.length - missing);
  }

  Future<PreparedPortableState> prepare(
    Directory root,
    Object? raw,
    String token, {
    LegacyResourceMode legacyMode = LegacyResourceMode.addMissing,
  }) async {
    final state = validateState(raw);
    var preferences = Map<String, dynamic>.from(state['native_preferences']);
    await native.validatePreferences(preferences);
    final snapshot = await native.begin();
    PreparedDirectorySwap? live2d;
    final packs = <PreparedDirectorySwap>[];
    try {
      if (includesResourceFiles(state)) {
        final models = Directory(p.join(root.path, 'live2d'));
        final incoming = Directory(p.join(root.path, 'stickers'));
        // A conflict or an explicit keep-local choice is never a reason to
        // accept a corrupt external tree. Never validate local shared maps
        // as if they had come from the external archive.
        await native.validateModels(snapshot, models);
        await stickers.validateSnapshotDirectory(incoming);
        final paths = List<String>.from(state['file_paths']['live2d']);
        final destination = snapshot.live2dDirectory;
        if (legacyMode == LegacyResourceMode.addMissing && paths.isNotEmpty &&
            destination != null && await _vacant(destination)) {
          live2d = await PreparedDirectorySwap.prepare(
            sourceDirectory: models, targetDirectory: destination,
            expectedPaths: paths, validatePath: safePath, token: token,
            fillEmptyOnly: true,
          );
        }
        // Old packages have no authority over a separately installed
        // DeepSeek profile. Keep the local active profile, even when filling
        // an empty Caicai slot. Pass the same merged map to crash recovery.
        final localProfiles = snapshot.preferences['live2d_profiles_v1'];
        final savedProfiles = preferences['live2d_profiles_v1'];
        preferences = {
          ...snapshot.preferences,
          for (final group in ['overlay_state', 'companion_runtime'])
            if (preferences.containsKey(group)) group: preferences[group],
          if (live2d != null) ...{
            'caicai_stage': preferences['caicai_stage'],
            if (localProfiles is Map) ...{
              'caicai_appearance': preferences['caicai_appearance'] ?? <String, dynamic>{},
              'live2d_profiles_v1': {
                for (final entry in localProfiles.entries)
                  if (entry.key != 'caicaiFingerprint') entry.key: entry.value,
                if (savedProfiles is Map && savedProfiles.containsKey('caicaiFingerprint'))
                  'caicaiFingerprint': savedProfiles['caicaiFingerprint'],
              },
            },
          },
        };
        await native.validatePreferences(preferences);
        if (legacyMode == LegacyResourceMode.addMissing) {
          final local = await stickerRoot;
          if (await FileSystemEntity.type(local.path, followLinks: false) ==
              FileSystemEntityType.link) {
            throw const FormatException('本机表情包目录异常，已停止恢复');
          }
          for (final entry in _legacyPacks(state).entries) {
            final target = Directory(p.join(local.path, entry.key));
            if (!await _vacant(target)) continue;
            packs.add(await PreparedDirectorySwap.prepare(
              sourceDirectory: Directory(p.join(incoming.path, entry.key)),
              targetDirectory: target, expectedPaths: entry.value,
              validatePath: safePath, token: token, fillEmptyOnly: true,
            ));
          }
        }
      }
      return PreparedPortableState(
        native, snapshot, secure, live2d, packs, preferences,
        SecureConfig.validatePortableSettings(state['secure_config']),
        await secure?.readPortableSettings(),
        SecureConfig.localOnlyEndpoints(state),
      );
    } catch (_) {
      try {
        await _rollbackPacks(packs);
      } finally {
        try {
          await live2d?.rollback();
        } finally {
          await native.finish(snapshot, commit: false);
        }
      }
      rethrow;
    }
  }

  Future<void> recover(Map<String, dynamic> record, {required bool committed}) async {
    final preferences = Map<String, dynamic>.from(record[
      committed ? 'preferences' : 'previousPreferences'] as Map);
    await native.recoverPreferences(preferences,
      Map<String, dynamic>.from(record['localState'] as Map? ?? {}),
      restoreModels: record['restoreModels'] == true,
      committed: committed,
    );
    final config = record[committed ? 'config' : 'previousConfig'];
    if (config is Map) {
      await secure?.replacePortableSettings(Map<String, String?>.from(config),
          restoringLocal: !committed, recovering: true,
          localOnly: SecureConfig.localOnlyEndpoints(record));
    }
  }

}

Future<void> _rollbackPacks(List<PreparedDirectorySwap> packs) async {
  Object? error;
  for (final pack in packs.reversed) {
    try {
      await pack.rollback();
    } catch (e) {
      error ??= e;
    }
  }
  if (error != null) throw error;
}

class PreparedPortableState {
  PreparedPortableState(
    this.native,
    this.snapshot,
    this.secure,
    this.live2d,
    this.stickerPacks,
    this.preferences,
    this.config,
    this.previousConfig,
    this.localOnly,
  );
  final NativePortableBackend native;
  final NativePortableSnapshot snapshot;
  final SecureConfig? secure;
  final PreparedDirectorySwap? live2d;
  final List<PreparedDirectorySwap> stickerPacks;
  bool get restoreModels => live2d != null;
  final Map<String, dynamic> preferences;
  final Map<String, String?> config;
  final Map<String, String?>? previousConfig;
  final Set<String> localOnly;
  Map<String, Object?> get recoveryRecord => {
    'preferences': preferences,
    'previousPreferences': snapshot.preferences,
    'config': config,
    'previousConfig': previousConfig,
    if (localOnly.isNotEmpty) 'local_only_endpoints': localOnly.toList(),
    'localState': snapshot.localRecoveryState,
    'restoreModels': restoreModels,
  };
  bool _finished = false;
  bool _configTouched = false;
  Future<void> activate({Future<void> Function(String)? onStage}) async {
    await live2d?.activate();
    for (final pack in stickerPacks) { await pack.activate(); }
    await native.apply(snapshot, preferences, restoreModels: restoreModels);
    final target = secure;
    if (target == null) return;
    await onStage?.call('secure');
    _configTouched = true;
    await target.replacePortableSettings(config, beforeRestore: previousConfig, localOnly: localOnly);
  }

  Future<void> rollback() async {
    if (_finished) return;
    try {
      await _rollbackPacks(stickerPacks);
    } finally {
      try {
        await live2d?.rollback();
      } finally {
        try {
          if (_configTouched && previousConfig != null)
            await secure?.replacePortableSettings(
              previousConfig!,
              restoringLocal: true,
            );
        } finally {
          await native.finish(snapshot, commit: false);
          _finished = true;
        }
      }
    }
  }

  Future<void> commit() async {
    if (_finished) return;
    // The database is authoritative now. Finish only after its transaction
    // succeeds; directory rollback candidates are private until this point.
    await native.finish(snapshot, commit: true);
    _finished = true;
    await live2d?.commit();
    for (final pack in stickerPacks) { await pack.commit(); }
  }
}
