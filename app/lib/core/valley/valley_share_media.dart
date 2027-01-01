import 'dart:io';

import 'package:crypto/crypto.dart';

import '../models/message_attachment.dart';
import '../storage/message_attachment_storage.dart';
import '../storage/pending_media_owner.dart';
import 'valley_sharing.dart';

/// Persist only the original validated redraw, under the ordinary outgoing
/// media reservation. The temporary replay remains independent of chat media.
class ValleyShareMedia {
  ValleyShareMedia._(this.attachment, this._file, this._digest);

  final MessageAttachment attachment;
  final File _file;
  final String _digest;

  static Future<ValleyShareMedia> attach(MessageAttachmentStorage storage,
      ValleyShareOffer offer, PendingMediaOwner owner) async {
    final picture = offer.picture!;
    final draft = await storage.prepareImageBytes(bytes:picture.png,
        source:'assistant_valley_replay', mimeType:'image/png');
    final saved = await storage.commitDraft(draft, messageId:offer.messageId,
        pendingOwner:owner);
    final attachment = saved.copyWith(
      visionStatus:MessageAttachment.visionCompletedStatus,
      visionSummary:picture.evidence,
      visionModel:'valley_replay',
      visionUpdatedAt:DateTime.now(),
    );
    return ValleyShareMedia._(attachment,
        await storage.fileFor(attachment.originalPath),picture.digest);
  }

  // Only file reads inside the message transaction. Never ask the main
  // database for its blob again while that transaction owns the connection.
  Future<bool> matches(ValleyShareOffer offer) async {
    try {
      return offer.messageId == attachment.messageId && offer.picture?.digest == _digest &&
          await _file.length() == attachment.byteSize &&
          sha256.convert(await _file.readAsBytes()).toString() == _digest;
    } catch (_) { return false; }
  }
}
