import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:qq_private_bridge/qq_private_bridge.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/qq_archive_schema.dart';
import 'package:ai_companion_localfirst/core/qq/qq_message_material.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_archive_reader.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_reply_delivery.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_reply_recovery.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_reply_tasks.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_store.dart';

// Use the real message encoding, receipt parsing and keying, but no network.
class _Api extends QqApi {
  _Api() : super(appId: 'fixture', secret: 'fixture');
  final calls = <Map<String, Object?>>[];
  QqApiException? rejectFirstPicture;
  bool omitId = false;

  @override
  Future<Map<String, dynamic>> authenticated(String method, String path,
      {Map<String, Object?>? body, bool sending = false, Future<bool> Function()? current}) async {
    calls.add({...?body, 'path': path});
    if (body?['msg_type'] == 7 && calls.length == 1 && rejectFirstPicture != null) {
      throw rejectFirstPicture!;
    }
    return {if (!omitId) 'id': 'receipt-${calls.length}', 'msg_idx': 40 + calls.length};
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late QqStore store;
  late QqReplyTasks tasks;
  late _Api api;
  late int now;
  const scope = 'fixture-r19', owner = 'owner';
  final cid = QqStore.conversationId(scope, 'group', 'g');

  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    store = QqStore(db);
    tasks = QqReplyTasks(store);
    api = _Api();
    now = DateTime.now().millisecondsSinceEpoch;
  });
  tearDown(() async {
    api.close();
    await db.closeForTesting();
  });

  Future<QqBatch> batch(String id) async {
    final fence = await store.capture();
    final seq = await store.append(fence: fence, scope: scope, kind: 'group', target: 'g',
        platformId: id, sender: 'peer', text: id, observedAt: now, receivedAt: now,
        mentioned: true, policy: 'p');
    return (await store.claim(fence, cid, seq!, now, policy: 'p'))!;
  }

  Future<String> deliver(QqBatch b, {required bool needsPicture, required String file,
      List<String> messages = const ['画好了']}) async {
    var confirmed = 0, picture = false;
    await tasks.saveDraft(b, {'raw': messages.join('\n')});
    try {
      await QqReplyDelivery(api, pause: (_) async {}).send(
        group: true, target: 'g', messageId: 'draw', text: messages.join('\n'), messages: messages,
        fileInfo: file, requireMedia: needsPicture && file.isNotEmpty, current: () async => true,
        planned: (count) => tasks.plan(b, count, groupImageRequired: needsPicture),
        beforeSend: () => store.mark(b, 'sending'),
        received: (seq, receipt) {
          confirmed++;
          store.received(b, seq, platformId: receipt.id, platformIndex: receipt.index);
        },
        confirmed: () => store.mark(b, 'sent_archive_pending'),
        confirmedPart: (seq, text, image, language) => tasks.confirmed(b, seq, text, image, language),
        sent: (seq, text, image) async {
          if (image) picture = true;
          await store.sentPart(b, seq, text, image ? '图' : '', now);
        },
      );
      return tasks.finishDelivery(b, confirmedParts: confirmed, groupImageRequired: needsPicture,
          imageSent: picture, sticker: '');
    } on QqDeliveryFailure catch (error) {
      await tasks.failure(b, 'send');
      await store.mark(b, error.state, confirmedParts: error.confirmed);
      return error.state;
    }
  }

  for (final stage in ['sending','sent_archive_pending','partially_sent','send_uncertain',
      'sent_archive_failed','legacy','foreign target','inherited']) {
    test('R29.7.17 a late AT cannot replay mixed work after restart: $stage', () async {
      final fence = await store.capture();
      Future<int?> add(String id, {bool mention = false}) => store.append(
          fence:fence, scope:scope, kind:'group', target:'g', platformId:id,
          sender:id, text:'合成消息', observedAt:now, receivedAt:now, mentioned:mention, policy:'p');
      final a = (await add('a'))!;
      final b = (await add('b'))!;
      final mixed = (await store.claim(fence,cid,b,now,policy:'p'))!;
      if (stage != 'legacy') await tasks.addressed(mixed,targetSeq:b);
      await tasks.saveDraft(mixed,{'raw':'不能重投的旧稿'});
      final sent = const {'legacy','foreign target','inherited'}.contains(stage);
      await store.mark(mixed,sent ? 'sent' : stage);
      final sql = await db.database;
      if (stage == 'foreign target' || stage == 'inherited') {
        final other = (await add('unrelated'))!;
        await store.mark((await store.claim(fence,cid,other,now,policy:'p'))!,'watching');
        await sql.update('qq_reply_tasks',{'draft':jsonEncode({
          QqReplyTasks.targetKey:stage == 'foreign target' ? other : b,
          QqReplyTasks.triggersKey:stage == 'foreign target' ? [a,b,other] : [b],
        })},where:'id=?',whereArgs:[mixed.id]);
      }
      store = QqStore(db);
      await store.recover(await store.capture());
      final old = (await sql.query('qq_reply_tasks',where:'id=?',whereArgs:[mixed.id])).single;
      if (stage == 'legacy') expect(old['draft'],'');
      if (stage == 'sending') expect(old['stage'],'send_uncertain');
      if (stage == 'sent_archive_pending') expect(old['stage'],'sent_archive_failed');
      expect(await add('a',mention:true),isNull);
      expect(await store.pending(cid),isEmpty);
      expect(await QqReplyRecovery(store).claim(fence,cid,now,'p'),isNull);
    });
  }

  for (final scenario in ['rejected', 'uncertain', 'before_upload']) {
    test('group picture $scenario keeps only the notice receipt and cannot auto-replay', () async {
      final first = await batch('draw');
      final uncertain = scenario == 'uncertain', early = scenario == 'before_upload';
      api.rejectFirstPicture = QqApiException(uncertain ? 'network' : 'http_403', uncertain: uncertain);
      final state = await deliver(first, needsPicture: true, file: early ? '' : 'picture',
          messages: early ? ['插画这次没上传成功。'] : uncertain ? ['画好了'] : ['画好了', '给你看']);
      expect(state, uncertain ? 'send_uncertain' : 'partially_sent');
      expect(api.calls.map((e) => e['msg_type']), early ? [0] : [7, 0]);
      expect(await QqReplyRecovery(store).defer(first, now), false);
      await store.recover(await store.capture());
      now += 1000;
      final next = await batch('follow');
      final prior = (await tasks.pending(next, now, 'p'))!;
      expect(prior.hint['planned_parts'], scenario == 'rejected' ? 2 : 1);
      expect(prior.hint['platform_confirmed'], true);
      expect(prior.hint['delivery_unknown'], uncertain);
      expect(prior.hint['all_parts_confirmed'], false);
      expect(prior.hint['previous_request_unfinished'], true);
      expect(prior.hint['image_confirmed'], false);
      final notice = prior.confirmations.single;
      expect(notice['image_status_only'], true);
      expect(notice['platform_id'], early ? 'receipt-1' : 'receipt-2');
      expect(prior.delivered, [notice['text']]);
      expect(prior.draft, isNull);
      expect(QqReplyTasks.mediaConfirmedOrUnknown(state, prior.row['draft'] as String), uncertain);
      expect(await tasks.consume(next, prior, cancel: false), true);
      await store.mark(next, 'failed');
      now += 1000;
      final again = (await tasks.pending(await batch('again'), now, 'p'))!;
      expect((again.hint['confirmed_parts'] as List).single['image_status_only'], true);
      expect(await QqReplyRecovery(store).defer(next, now), false);
    });
  }

  test('confirmed split picture and ordinary text still complete normally', () async {
    api.rejectFirstPicture = QqApiException('api_22006');
    expect(await deliver(await batch('draw'), needsPicture: true, file: 'picture'), 'sent');
    expect(api.calls.map((e) => e['msg_type']), [7, 7, 0]);
    now += 1000;
    final next = await batch('follow');
    expect(await tasks.pending(next, now, 'p'), isNull);
    expect(await deliver(next, needsPicture: false, file: '', messages: ['插画这次没上传成功。']), 'sent');
    final sql = await db.database;
    expect(await sql.query('qq_images'), hasLength(1));
    expect((await sql.query('qq_reply_tasks')).every((r) => r['stage'] == 'sent' && r['draft'] == ''), true);
  });

  Future<String> quote(String id, {String reply = '', String index = '', String target = owner,
      String kind = 'private'}) async {
    final seq = await store.append(fence: await store.capture(), scope: scope, kind: kind, target: target,
        platformId: id, sender: target, text: '具体呢', observedAt: now, receivedAt: now, replyTo: reply,
        contextMeta: QqMessageMaterial(kind: 'quote', reference: index).encode());
    final sql = await db.database;
    final row = (await sql.query('qq_archive', where: 'seq=?', whereArgs: [seq])).single;
    return QqArchiveReader(sql).render(row);
  }

  test('active share stays quotable by real id or index only in the owner chat after restore', () async {
    await api.sendMessage(group: false, target: owner, messageId: '', sequence: 1, text: '周六看珊瑚');
    final receipt = api.receiptFor(group: false, target: owner, messageId: '', sequence: 1);
    expect(api.calls.single.containsKey('msg_id'), false);
    expect(api.calls.single['path'], '/v2/users/owner/messages');
    final sql = await db.database;
    for (var i = 0; i < 2; i++) {
      await sql.transaction((txn) => QqStore.archiveOwnerShare(txn, scope: scope, owner: owner,
          shareId: 'local', text: '周六看珊瑚', at: now, platformId: receipt.id, platformIndex: receipt.index));
    }
    expect(api.calls, hasLength(1));
    final archived = (await sql.query('qq_archive')).single;
    expect(archived['platform_id'], 'receipt-1');
    expect(QqMessageMaterial.fromRow(archived).index, '41');
    await QqArchiveSchema.restored(sql);
    now += 1000;
    expect(await quote('by-id', reply: 'receipt-1'), contains('周六看珊瑚'));
    expect(await quote('by-index', index: '41'), contains('周六看珊瑚'));
    expect(await quote('local-id', reply: 'share:local'), isNot(contains('quoted_assistant')));
    expect(await quote('other-user', reply: 'receipt-1', target: 'other'), isNot(contains('quoted_assistant')));
    expect(await quote('other-kind', index: '41', kind: 'group'), isNot(contains('quoted_assistant')));
  });

  test('missing active receipt remains uncertain and cannot borrow a passive message id', () async {
    await api.sendMessage(group: false, target: owner, messageId: 'passive', sequence: 1, text: '普通回复');
    api.omitId = true;
    await expectLater(api.sendMessage(group: false, target: owner, messageId: '', sequence: 1, text: '主动分享'),
        throwsA(isA<QqApiException>().having((e) => e.uncertain, 'uncertain', true)));
    expect(api.receiptFor(group: false, target: owner, messageId: '', sequence: 1).id, isEmpty);
    expect(api.calls, hasLength(2));
    expect(await (await db.database).query('qq_archive'), isEmpty);
  });
}
