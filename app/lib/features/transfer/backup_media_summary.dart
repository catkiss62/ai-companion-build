import '../../core/sync/snapshot_service.dart';

/// Results of this export, independent of the system picker's ZIP checks.
/// Counts for the two libraries refer to the current save only.
({String details, String warning}) backupMediaSummary(SnapshotMetadata data) {
  final light = data.lightweight;
  final uncheckedImages = data.imageCount - data.libraryImageCount;
  final extra = data.imageCount + data.fixedAlbumImageCount - data.albumOriginalCount;
  final originals = data.includedImageCount + data.fixedAlbumImageCount;
  final uncheckedSongs = data.songCount - data.librarySongCount;
  final details = <String>[
    if (data.albumOriginalCount > 0)
      '相册原图共 ${data.albumOriginalCount} 张'
          '${data.fixedAlbumImageCount > 0 ? '，其中 ${data.fixedAlbumImageCount} 张固定保留原图' : ''}。'
          '${extra > 0 ? '另有 $extra 张相册外图片参与核对。' : ''}',
    if (data.imageCount > 0)
      '本次可精简的图片中，图片库已核实 ${data.libraryImageCount}/${data.imageCount} 张'
          '${uncheckedImages > 0 ? '，未核实 $uncheckedImages 张' : ''}。',
    if (originals > 0) '共 $originals 张原图随包保存。',
    if (data.externalImageCount > 0)
      '${data.externalImageCount} 张图随包保存预览，恢复原图需保留对应的图片库。',
    if (data.chatPreviewCount > 0)
      '其中 ${data.chatPreviewCount} 张与聊天记录共用，请用本版或更新版本恢复。',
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
