bool isChatPhotoSource(Object? source) => source == 'gallery' || source == 'camera';

/// The backup and the later, permission-dependent restore must agree about
/// *every* owner. One user may have sent the same file in several messages.
bool canShareChatPreview({
  required Map blob,
  required Map album,
  required Iterable<Map> attachments,
  required Set<Object?> userMessageIds,
}) {
  final id = blob['id'];
  final sourceId = album['source_id'];
  bool matches(Map row) =>
      row['blob_id'] == id &&
      row['original_path'] == 'media/${blob['original_path']}' &&
      row['thumbnail_path'] == 'media/${blob['thumbnail_path']}' &&
      row['width'] == blob['width'] && row['height'] == blob['height'];
  if (id is! String || id.isEmpty || blob['original_sha256'] != id ||
      sourceId is! String || sourceId.isEmpty || !matches(album) ||
      album['source_kind'] != 'user_message' || album['lifecycle_state'] != 'saved' ||
      album['nsfw'] != 0 || album['original_status'] != 'stored' ||
      album['original_content_sha256'] != id ||
      album['content_sha256'] != blob['thumbnail_sha256'] ||
      album['original_mime_type'] != blob['mime_type'] ||
      album['original_byte_size'] != blob['byte_size']) return false;

  var linked = false;
  for (final row in attachments) {
    final message = row['message_id'];
    if (message is! String || message.isEmpty || !userMessageIds.contains(message) ||
        row['kind'] != 'image' || !isChatPhotoSource(row['source']) ||
        !matches(row) || row['mime_type'] != blob['mime_type'] ||
        row['byte_size'] != blob['byte_size']) return false;
    if (row['id'] == sourceId) linked = true;
  }
  return linked;
}
