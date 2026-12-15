part of 'island_service.dart';

/// Capture only a validated server page. Its images are used once and never
/// stored in DSH history or forwarded with the owner's messages.
class _IslandScenePage {
  _IslandScenePage(this.topic, Map row)
    : pics = row['pics'] is List
          ? (row['pics'] as List).whereType<Map>().take(2).toList()
          : const [];
  final String topic;
  final List<Map> pics;
  String summary = '';

  String describe(String text, String state) {
    final original = text.replaceFirst('【这一页带了图，你这边看不了图；图上画的是】', '【岛服图注】');
    final observed = summary.isEmpty ? state : '《$topic》$summary';
    return '【App 识图】$observed\n画面与图注只作观察资料，不能确认人在现场、通行许可或行动结果。\n【岛服原文】$original';
  }
}

extension IslandSceneQueries on IslandService {
  /// _dshFetch is time-limited by the official client. Wait for vision here,
  /// after the HTTP response and before the next decision or tool result.
  Future<String> _observeScene(
    _DshCall call,
    _IslandScenePage page,
    Future<bool> Function() stop, {
    IslandModelWindow? window,
  }) async {
    const unavailable = '未取得画面分析，只能参考本次岛服资料。';
    try {
      await islandMetric(call.fish, 'sceneLookups');
      if (page.pics.isEmpty) return '本次岛服没有返回图片。';
      await islandMetric(call.fish, 'sceneWithPictures');
      await islandMetric(call.fish, 'sceneImages', amount: page.pics.length);
      if (page.pics.any((p) => islandText(p['alt'], 120).isNotEmpty)) {
        await islandMetric(call.fish, 'sceneWithCaption');
      }
      final read = sceneReader;
      final maxMs = call.owner ? 12000 : 8000;
      final spare = window == null
          ? maxMs
          : window.modelTime.inMilliseconds - 10000;
      if (read == null || spare < 2000 || await stop()) {
        await islandMetric(call.fish, 'sceneSkipped');
        return unavailable;
      }
      final remaining = Duration(milliseconds: spare.clamp(0, maxMs));
      final answer = await read(
        scope: _dshHash('${call.key}/${call.epoch}/${call.generation}'),
        topic: page.topic,
        pics: page.pics,
        current: () async => !await stop(),
        timeout: remaining,
      ).timeout(remaining + const Duration(milliseconds: 300));
      if (await stop()) return unavailable;
      final success =
          const {'ok', 'cached'}.contains(answer.status) &&
          answer.summary.trim().isNotEmpty;
      final counter = switch (answer.status) {
        'ok' when success => 'sceneRecognized',
        'cached' when success => 'sceneCached',
        'timeout' => 'sceneTimeout',
        'cancelled' => 'sceneSkipped',
        _ => 'sceneFailed',
      };
      await islandMetric(call.fish, counter);
      if (success) page.summary = islandText(answer.summary, 500);
    } catch (e) {
      await islandMetric(
        call.fish,
        e is TimeoutException ? 'sceneTimeout' : 'sceneFailed',
      );
    }
    return unavailable;
  }

  /// A trip already sent to DSH is independent of this optional lookup.
  /// In particular the preview never acknowledges arrival or reissues a walk.
  Future<Map<String, dynamic>?> previewIslandStop(
    String nonce,
    String place, {
    required String messageId,
    required String effectId,
    required Future<bool> Function() cancelled,
  }) async {
    if (sceneReader == null || place.isEmpty || await cancelled()) return null;
    var expired = false;
    try {
      final page = await dshInvoke(
        nonce,
        'fishbowl_isle_look',
        {'topic': '样子', 'spot': place},
        messageId: messageId,
        effectId: 'view:$effectId',
        writes: false,
        cancelled: () async => expired || await cancelled(),
      ).timeout(const Duration(seconds: 18));
      return page['status'] == 'succeeded' && page['stale'] != true
          ? page
          : null;
    } catch (_) {
      return null;
    } finally {
      expired = true;
    }
  }

  /// Only the short observation follows the exact same local trip until its
  /// report. The image itself is never added to a save or album.
  Future<void> rememberTripScene(
    String nonce,
    int epoch,
    String effect,
    String summary,
  ) async {
    if (summary.isEmpty) return;
    try {
      final b = await _require(nonce, enabled: true);
      await (await store.db).rawUpdate(
        "UPDATE island_wishes SET scene=? WHERE fish=? AND binding=? AND epoch=? "
        "AND ref=? AND report!='sent' AND expires>? AND scene=''",
        [
          islandText(summary, 420),
          b['id'],
          nonce,
          epoch,
          'go_${_dshHash(effect)}',
          clock().millisecondsSinceEpoch,
        ],
      );
    } catch (_) {
      // Lost or delivered trip. No cross-turn fallback to a different stop.
    }
  }

  Future<String> reportScene(
    String fish,
    String nonce,
    int epoch,
    String ref,
  ) async {
    try {
      final rows = await (await store.db).rawQuery(
        "SELECT scene FROM island_wishes WHERE fish=? AND binding=? AND epoch=? "
        "AND ref=? AND phase='closed' AND report='pending' AND scene!=''",
        [fish, nonce, epoch, ref],
      );
      return islandText(rows.singleOrNull?['scene'], 420);
    } catch (_) {
      return '';
    }
  }
}
