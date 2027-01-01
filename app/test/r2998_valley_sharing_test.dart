import 'dart:io';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/desire/game_share_pace.dart';
import 'package:ai_companion_localfirst/core/memory/valley_memory_origin.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/storage/message_attachment_storage.dart';
import 'package:ai_companion_localfirst/core/storage/pending_media_owner.dart';
import 'package:ai_companion_localfirst/core/valley/valley_share_choice.dart';
import 'package:ai_companion_localfirst/core/valley/valley_share_media.dart';
import 'package:ai_companion_localfirst/core/valley/valley_sharing.dart';
import 'package:ai_companion_localfirst/core/valley/valley_vision.dart'
    show ReplayConsent, SavedReplays;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:uuid/uuid.dart';

import 'r2998_valley_frame_test.dart' show ShareFrameDevice;
import 'valley_fishing_test.dart' show factRow, failure;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late ShareFrameDevice d;
  late Directory dir;
  late ValleySharing shares;
  late int plans;
  ValleyShareChoice? choice;
  Future<bool> yes() async => true;
  Future<void> Function()? interrupt;
  const channel = MethodChannel('plugins.flutter.io/path_provider');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  ValleySharing service() => ValleySharing.inject(d.device.link, () async => dir,
      vision:d.vision, delivered:(id) async => (await db.messageById(id))?.isProactive == true,
      plan:(facts,episodes,current) async {
        expect(await current(),isTrue);
        plans++;
        expect(episodes.first, contains('远观'));
        expect(episodes.join(),isNot(contains(d.grant)));
        expect(episodes.join(),isNot(contains(d.entries.first['event'] as String)));
        expect(episodes[1],isNot(contains('上次保存')));
        await interrupt?.call();
        return choice;
      });

  void saved(int at) {
    final revision = const Uuid().v4();
    d.device.row = {...d.device.row,'savedAt':at,'revision':revision,'eventSavedAt':d.now-5000};
    d.device.factOverride = (topic) async => {...factRow(topic),'savedAt':at,'revision':revision};
    d.view.access.addAll({'savedAt':at,'revision':revision});
  }

  Future<void> grant() async {
    final events = d.entries.toList();
    d.entries.clear();
    saved(d.now-4000);
    await shares.enable(includeResults:true,current:yes);
    await shares.enablePictures(current:yes);
    expect(await shares.picturesEnabled(),isTrue);
    d.entries.addAll(events);
    saved(d.now);
  }

  Future<ValleyShareOffer> next() async => (await shares.offer(DateTime.now()))!;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('valley-delivery-');
    messenger.setMockMethodCallHandler(channel, (_) async => dir.path);
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    d = ShareFrameDevice();
    await d.init(db);
    shares = service();
    plans = 0;
    interrupt = null;
    choice = const ValleyShareChoice.picture(1,2);
  });
  tearDown(() async {
    await d.close();
    await db.closeForTesting();
    messenger.setMockMethodCallHandler(channel,null);
    await dir.delete(recursive:true);
  });

  test('R29.9.8 no implicit expansion, no old backlog, revoke across epochs',() async {
    await shares.enable(includeResults:false,current:yes);
    await expectLater(shares.enablePictures(current:yes),failure('facts_disabled'));
    await shares.enable(includeResults:true,current:yes);
    expect(await shares.picturesEnabled(),isFalse);
    await shares.enablePictures(current:yes);
    expect(await shares.offer(DateTime.now()),isNull);
    await d.vision.disableReplay();
    expect(await shares.picturesEnabled(),isFalse);
    await (await d.vision.session(yes)).enableReplay();
    expect(await shares.picturesEnabled(),isFalse);
    await shares.disable();
    expect(await shares.hasPictureConsent(),isFalse);
  });

  test('R29.9.8 one offer survives competition with no early pixels or repeated plan',() async {
    await grant();
    final offer = await next();
    expect(offer.cast,isNull);
    expect(offer.details,isEmpty);
    expect(await shares.nominate(offer,yes),isTrue);
    expect(d.sent,isEmpty);
    expect(await shares.stageDelivery(offer),isFalse);
    shares = service();
    final again = await next();
    expect(offer.messageId,again.messageId);
    final checks = d.view.events.length;
    expect(await shares.nominate(again,yes),isTrue);
    // The reused choice must only validate the frozen book, never start
    // another session or re-open every event in the catalogue.
    expect(d.view.events.length - checks,lessThanOrEqualTo(1));
    expect(plans,1);
    expect(await shares.preparePicture(again,yes),isTrue);
    expect(d.view.requests,1);
    expect(again.prompt,contains('远观'));
    expect(again.prompt,contains('中段'));
    expect(again.prompt,isNot(contains('农田')));
    expect(again.prompt,isNot(contains(d.grant)));
    expect(again.picture!.digest,d.digest);
    expect(await shares.current(again),isTrue);
    d.override['digest'] = 'f'*64;
    expect(await shares.current(again),isFalse);
    expect(await shares.stageDelivery(again),isFalse);
  });

  test('R29.9.8 only the narrated encounter supplies memory evidence for an image',() async {
    await grant();
    d.device.row = {...d.device.row, 'seq':2,'at':1810,'eventSavedAt':d.now};
    final offer = await next();
    expect(offer.cast,isNotNull);
    final id = offer.messageId;
    expect(await shares.nominate(offer,yes),isTrue);
    expect(await shares.preparePicture(offer,yes),isTrue);
    expect(offer.messageId,id);
    expect(offer.narratedCast,isNull);
    expect(offer.narratedFacts.single,contains('黑曜海龙'));
    expect(offer.prompt,isNot(contains('鲫鱼')));
    const text = '远处有条黑曜海龙！现实里还在下雨。';
    final facts = ValleyMemoryOrigin.factClauses(text,offer.narratedFacts);
    expect(ValleyMemoryOrigin.factDetail('远处有条黑曜海龙',facts),isTrue);
    expect(ValleyMemoryOrigin.factDetail('现实里还在下雨',facts),isFalse);
  });

  test('R29.9.8 user interruption or transport failure is not a refusal',() async {
    await grant();
    final offer = await next();
    expect(await shares.nominate(offer,() async => false),isFalse);
    expect(plans,0);
    choice = null;
    expect(await shares.nominate(offer,yes),isFalse);
    expect(await service().nominate(await next(),yes),isFalse);
    expect(plans,1);
    await grant();
    choice = const ValleyShareChoice.wait();
    expect(await shares.nominate(await next(),yes),isFalse);
    expect(await shares.offer(DateTime.now()),isNull);
    expect(d.sent,isEmpty);
  });

  test('R29.9.8 explicit text-only and missing recognition never attach or claim a picture',() async {
    await grant();
    choice = const ValleyShareChoice.text();
    final offer = await next();
    expect(await shares.nominate(offer,yes),isTrue);
    expect(await shares.preparePicture(offer,yes),isTrue);
    expect(offer.picture,isNull);
    expect(d.sent,isEmpty);
    expect(offer.prompt,contains('没有配图'));
    await grant();
    choice = const ValleyShareChoice.picture(1,2);
    final retry = await next();
    d.noAnswer = true;
    expect(await shares.nominate(retry,yes),isTrue);
    expect(await shares.preparePicture(retry,yes),isTrue);
    expect(retry.picture,isNull);
    expect(retry.prompt,contains('只有文字'));
    expect(retry.prompt,contains('远观'));
    expect(retry.prompt,isNot(contains('农田')));
  });

  test('R29.9.8 older farm frame never selected as a substitute for today',() async {
    await grant();
    choice = const ValleyShareChoice.picture(2,1);
    final offer = await next();
    expect(await shares.nominate(offer,yes),isTrue);
    expect(await shares.preparePicture(offer,yes),isTrue);
    expect(d.sent,isEmpty);
    expect(offer.picture,isNull);
    expect(offer.prompt,contains('公共农田'));
    expect(await shares.offer(DateTime.fromMillisecondsSinceEpoch(d.now)
        .add(const Duration(hours:24))),isNull);
  });

  test('R29.9.8 late plan, revoked picture, regrant and changed branch all stop old work',() async {
    await grant();
    interrupt = shares.disablePictures;
    expect(await shares.nominate(await next(),yes),isFalse);
    expect(await shares.offer(DateTime.now()),isNull);
    await grant();
    interrupt = null;
    final pending = await next();
    expect(await shares.nominate(pending,yes),isTrue);
    d.view.during = shares.disablePictures;
    expect(await shares.preparePicture(pending,yes),isFalse);
    expect(await shares.stageDelivery(pending),isFalse);
    await grant();
    expect(await shares.current(pending),isFalse);
    final fresh = await next();
    d.device.row = {...d.device.row,'branch':const Uuid().v4()};
    expect(await shares.current(fresh),isFalse);
  });

  test('R29.9.8 actual attachment, SQL replay guard and restart after commit deliver once',() async {
    await grant();
    final offer = await next();
    expect(await shares.nominate(offer,yes),isTrue);
    expect(await shares.preparePicture(offer,yes),isTrue);
    expect(await db.tryAcquireProactiveLease(),isTrue);
    final fence = (await db.captureBrainWorkFence(leaseKey:'proactive_lease_until'))!;
    final owner = PendingMediaOwner.proactive(messageId:offer.messageId,fence:fence);
    final storage = MessageAttachmentStorage(db:db);
    final media = await ValleyShareMedia.attach(storage,offer,owner);
    expect(await media.matches(offer),isTrue);
    final now = DateTime(2027,1,1,15);
    final sql = await db.database;
    Future<bool> stage(DateTime time,{bool omit=false}) => sql.transaction((txn) =>
        ValleyShareMedia.stage(txn,shares,offer,omit ? null : media,time,clock:()=>time));
    expect(await stage(DateTime(2027,1,1,4)),isFalse);
    expect(await stage(now,omit:true),isFalse);
    expect(await sql.transaction((txn) => ValleyShareMedia.stage(txn,shares,offer,media,now,
        clock:()=>DateTime(2027,1,2,0,1))),isFalse);
    expect(await service().offer(DateTime.now()),isNotNull);
    final message = ChatMessage(id:offer.messageId,role:'assistant',content:'山谷里远远看见它了！',
        isProactive:true,createdAt:now,attachments:[media.attachment]);
    Future<String?> commit() => db.commitProactiveMessageIfCurrent(
        evaluationStartedAt:now,deliveryAt:now,message:message,workFence:fence,
        unsolicitedGameShare:true,pendingMediaOwner:owner,
        valleyShareGuard:(txn) => ValleyShareMedia.stage(txn,shares,offer,media,now,clock:()=>now));
    expect(await commit(),isNull);
    await offer.noteDelivered();
    expect(await d.vision.lastStage(), '对话已提交');
    final read = (await db.messageById(message.id))!;
    expect(read.attachments.single.blobId,media.attachment.blobId);
    expect(read.attachments.single.visionCompleted,isTrue);
    expect(await GameSharePace.blocked(await db.database,now),isNotNull);
    // No consume: simulate the app dying after insert and before notification.
    expect(await service().offer(DateTime.now()),isNull);
    expect(await (await db.database).query('messages',where:'id=?',whereArgs:[message.id]),hasLength(1));
    await db.releaseProactiveLease();
  });
}
