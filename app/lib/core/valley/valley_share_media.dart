import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:sqflite/sqflite.dart';

import '../desire/daily_wake_store.dart';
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
      visionSummary:'拉拉米山谷游戏回放重绘，${offer.narratedFacts.single}',
      visionModel:'valley_replay',
      visionUpdatedAt:DateTime.now(),
    );
    return ValleyShareMedia._(attachment,
        await storage.fileFor(attachment.originalPath),picture.digest);
  }

  /// Last check in the same SQL transaction as the message. Verification of
  /// the game and the actual file can cross midnight after budget selection.
  static Future<bool> stage(DatabaseExecutor txn, ValleySharing sharing,
      ValleyShareOffer offer, ValleyShareMedia? media, DateTime started,
      {DateTime Function()? clock}) async {
    if ((offer.picture != null) != (media != null)) return false;
    if (!await sharing.stageDelivery(offer)) return false;
    if (media != null && !await media.matches(offer)) return false;
    final now = clock?.call() ?? DateTime.now();
    if (DailyWakeStore.keyFor(now) != DailyWakeStore.keyFor(started)) return false;
    return !(await DailyWakeStore.read(txn,now)).beforeWake(now) &&
        await sharing.deliveryCurrent(offer);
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
