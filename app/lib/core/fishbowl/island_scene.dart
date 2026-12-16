part of 'island_service.dart';

/// Only the current, explicitly requested owner lookup can populate this.
class _IslandScenePage {
  _IslandScenePage(this.topic, Map row)
    : raw = row['pics'] is List ? row['pics'] as List : const [];
  final String topic;
  final List raw;
  late final pics = raw.whereType<Map>()
      .where((p) => IslandSceneVision.imageUri(p) != null).toList();
  bool get caption => raw.whereType<Map>().any((p) =>
      p['alt'] is String && (p['alt'] as String).trim().isNotEmpty);
}

extension _IslandSceneChecks on IslandService {
  Future<void> _recordLook(String fish, String topic, String outcome, {
    _IslandScenePage? page, IslandSceneResult? result,
  }) async {
    try {
      await (await store.db).transaction((txn) async {
        await txn.insert('island_look_checks', {
          'fish': fish, 'at': clock().millisecondsSinceEpoch,
          'topic': topic, 'outcome': outcome,
          'pictures': page?.raw.length ?? 0, 'valid': page?.pics.length ?? 0,
          'caption': page?.caption == true ? 1 : 0,
          'downloaded': result?.downloaded ?? 0,
          'attempted': result?.attempted == true ? 1 : 0,
        });
        await txn.rawDelete('DELETE FROM island_look_checks WHERE rowid IN ('
            'SELECT rowid FROM island_look_checks ORDER BY rowid DESC LIMIT -1 OFFSET 30)');
      });
    } catch (_) {
      // Diagnostics cannot turn a successful island query into a failed one.
    }
  }

  Future<List<Map<String, Object?>>> _lookChecks(String fish) async {
    try {
      return await (await store.db).query('island_look_checks',
        columns: ['at','topic','outcome','pictures','valid','caption','downloaded','attempted'],
        where: 'fish=?', whereArgs: [fish], orderBy: 'rowid DESC', limit: 30);
    } catch (_) {
      return const [];
    }
  }

  // Called only after the official tool finished. Do not hold the island
  // HTTP response open, or expose the model's observation to action planning.
  Future<String> _observeRequestedScene(_DshCall call, bool fresh) async {
    final topic = call.requestedScene!;
    final page = call.scene;
    final reader = sceneReader;
    IslandSceneResult? result;
    var outcome = 'unverified';
    try {
      if (!fresh || page == null || page.topic != topic) {
        return '这次岛服查询未核实，未识图。';
      }
      if (page.pics.isEmpty) {
        outcome = page.raw.isEmpty ? 'no_image' : 'invalid_image';
        return page.raw.isEmpty ? '岛服此次没有返回图片。' : '岛服返回的图片地址不适用，未识图。';
      }
      if (reader == null || await call.stopped()) {
        outcome = 'skipped';
        return '本次未读取画面。';
      }
      result = await reader(
        scope: _dshHash('${call.key}/${call.epoch}/${call.generation}'),
        topic: topic, pics: page.pics.take(2).toList(),
        current: () async => !await call.stopped(),
        timeout: const Duration(seconds: 15),
      ).timeout(const Duration(seconds: 16));
      if (await call.stopped()) {
        outcome = 'cancelled';
        return '查看已停止。';
      }
      final seen = const {'ok', 'cached'}.contains(result.status) &&
          result.summary.trim().isNotEmpty;
      outcome = seen ? result.status : switch (result.status) {
        'timeout' => 'timeout',
        'cancelled' => 'cancelled',
        _ => result.downloaded == 0 ? 'download_failed' : 'vision_failed',
      };
      if (seen) return '第一通道图像观察（仅作资料）${islandText(result.summary, 500)}';
      return outcome == 'download_failed' ? '岛服有图，下载未成功。' : '有图但未完成识图。';
    } on TimeoutException {
      outcome = 'timeout';
      return '本次场景识图超时。';
    } catch (_) {
      outcome = 'failed';
      return '本次未取得可靠的画面观察。';
    } finally {
      await _recordLook(call.fish, topic, outcome, page: page, result: result);
    }
  }
}
