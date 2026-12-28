import '../../core/sync/snapshot_service.dart';

enum _AlbumStage { save, review, restored }

Iterable<String> _albumLines(SnapshotMetadata data, _AlbumStage stage) sync* {
  final album = data.albumSummary;
  if (album == null) return;
  if (album.total > 0) {
    final verb = stage == _AlbumStage.restored ? '已恢复' : '已核实';
    yield '相册原图$verb ${album.available}/${album.total} 张。';
    final sources = [
      '随档原图 ${album.bundled} 张',
      if (album.local > 0)
        stage == _AlbumStage.save ? '另 ${album.local} 张随档保存预览' : '本机找回 ${album.local} 张',
      if (album.unresolved > 0) '${album.unresolved} 张仅有预览',
      if (album.missing > album.unresolved) '${album.missing - album.unresolved} 张在备份前就缺少原图',
    ];
    yield '${sources.join('，')}。';
  }
  if (album.pendingDeletion > 0 || album.duplicates > 0) {
    final rows = album.total + album.pendingDeletion + album.duplicates;
    final excluded = [
      if (album.pendingDeletion > 0) '${album.pendingDeletion} 条待删除',
      if (album.duplicates > 0) '${album.duplicates} 条重复引用',
    ];
    yield '相册共 $rows 条，${excluded.join('、')}，未计入原图总数。';
  }
}

/// The confirmation is shown after staging, before the user has committed.
String restoreMediaSummary(SnapshotMetadata data, {required bool restored}) {
  final album = data.albumSummary;
  final missing = data.unresolvedImageCount;
  final otherMissing = album?.outsideUnresolved ?? missing;
  final otherFound = (album?.outsidePreviews ?? data.externalImageCount) - otherMissing;
  final previous = data.previewOnlyCount - missing;
  return [
    ..._albumLines(data, restored ? _AlbumStage.restored : _AlbumStage.review),
    if (otherFound > 0 || otherMissing > 0)
      '相册外图片从本机找回 $otherFound 张原图${otherMissing > 0 ? '，另 $otherMissing 张仅有预览' : ''}。',
    if (previous > 0)
      '整份备份中有 $previous 张图在保存前就只有预览。',
    if (missing > 0 || previous > 0)
      '如有原图片库，请在「图片库与歌曲库」重新授权原目录。恢复后也可手动核对并找回原图。',
    if (data.bundledSongCount > 0)
      '存档包含 ${data.bundledSongCount} 首录音。',
  ].join('\n');
}

/// Results of this export, independent of the system picker's ZIP checks.
/// Counts for the two libraries refer to the current save only.
({String details, String warning}) backupMediaSummary(SnapshotMetadata data) {
  final light = data.lightweight;
  final uncheckedImages = data.imageCount - data.libraryImageCount;
  final extra = data.imageCount + data.fixedAlbumImageCount - data.albumOriginalCount;
  final extraPreviews = data.albumSummary?.outsidePreviews ?? data.externalImageCount;
  final uncheckedSongs = data.songCount - data.librarySongCount;
  final details = <String>[
    ..._albumLines(data, _AlbumStage.save),
    if (data.fixedAlbumImageCount > 0)
      '其中 ${data.fixedAlbumImageCount} 张固定保留原图。',
    if (extra > 0 && extra >= extraPreviews)
      '另有 $extra 张相册外图片，随档原图 ${extra - extraPreviews} 张${extraPreviews > 0 ? '，另 $extraPreviews 张随档保存预览' : ''}。',
    if (uncheckedImages > 0)
      '图片库中有 $uncheckedImages 张未核实，已随档保存原图。',
    if (data.externalImageCount > 0) '恢复预览图对应的原图需保留图片库。',
    if (data.chatPreviewCount > 0)
      '有 ${data.chatPreviewCount} 张预览图与聊天记录共用，请用本版或更新版本恢复。',
    if (data.songCount > 0)
      '歌曲库已核实 ${data.librarySongCount}/${data.songCount} 首'
          '${uncheckedSongs > 0 ? '，未核实 $uncheckedSongs 首' : ''}。'
          '${light ? '仅保存歌曲记录，换机请带上歌曲库。' : '随包保存 ${data.bundledSongCount} 首录音。'}',
  ];
  final warnings = <String>[
    if (data.previewOnlyCount > 0)
      '${data.previewOnlyCount} 张图在备份前就只有预览，原图未随包保存。',
    if (data.missingMediaWarning.isNotEmpty) data.missingMediaWarning,
    if (data.missingSongCount > 0)
      light
          ? '${data.missingSongCount} 首录音没有核实到歌曲库副本，换机可能无法找回。'
          : '${data.missingSongCount} 首录音未能随包保存，单靠此档无法找回这些录音。',
    if (data.missingSongCount > 0)
      '请到「图片库与歌曲库」打开本地歌曲库，补存并找回后重新备份。',
  ];
  return (details: details.join('\n'), warning: warnings.join('\n'));
}
