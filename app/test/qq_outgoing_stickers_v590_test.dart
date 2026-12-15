import 'dart:convert';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_addressing.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_outgoing_stickers.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_reply_delivery.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qq_private_bridge/qq_private_bridge.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Api extends QqApi {
  _Api() : super(appId: 'fixture', secret: 'fixture');
  String known = '';
  bool split = false;

  @override
  bool confirmedMessage({
    required bool group,
    required String target,
    required String platformId,
  }) => group && target == 'one' && known == platformId;

  @override
  Future<void> sendMessage({
    required bool group,
    required String target,
    required String messageId,
    required int sequence,
    String text = '',
    String fileInfo = '',
    Future<bool> Function()? current,
  }) async {
    if (split && text.isNotEmpty && fileInfo.isNotEmpty)
      throw QqApiException('api_22006');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late QqStore store;
  late _Api api;
  late QqBatch batch;
  late QqAddressing addressing;
  late QqOutgoingStickers recent;
  const scope = 'account';
  final cid = QqStore.conversationId(scope, 'group', 'one');
  final selfKey = 'qq_self_group_openid_v1:${QqStore.hash([scope, 'one'])}';

  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    store = QqStore(db);
    api = _Api();
    addTearDown(api.close);
    addressing = QqAddressing(store, api);
    recent = QqOutgoingStickers();
    final conversation = {
      'id': cid,
      'kind': 'group',
      'target': 'one',
      'scope': scope,
    };
    await (await db.database).insert('qq_conversations', conversation);
    batch = QqBatch(
      'batch',
      conversation,
      [],
      await store.capture(conversationId: cid),
    );
  });

  Future<bool> allowed({
    String sender = 'member',
    String text = '图片配字',
    String digest = 'abc',
    int received = 1001,
    String identity = 'current',
    int owner = 0,
  }) => addressing.canCollect(
    batch,
    {
      'role': 'user',
      'conversation_id': cid,
      'platform_id': 'p',
      'sender': sender,
      'owner': owner,
      'content': text,
      'accepted_identity': identity,
      'received_at': received,
    },
    digest,
    recent,
  );

  test(
    'the original author is checked again against the bot ID learned for this group',
    () async {
      expect(await allowed(), isTrue);
      await addressing.inspect(
        {
          'id': 'another',
          'author': {'member_openid': 'peer'},
          'content': '<@member>',
          '_trusted_event_type': 'GROUP_MESSAGE_CREATE',
          'mentions': [
            {'member_openid': 'member', 'scope': 'single', 'is_you': true},
          ],
        },
        batch.fence,
        scope: scope,
        group: 'one',
      );
      expect(await db.getSetting(selfKey), jsonEncode('member'));
      expect(await allowed(digest: 'reencoded by QQ'), isFalse);
      expect(await allowed(text: ''), isFalse);
      expect(await allowed(sender: 'peer'), isTrue);
    },
  );

  test(
    'receipt after ingress protects both live and archived copies',
    () async {
      expect(await allowed(), isTrue);
      api.known = 'p';
      expect(await allowed(), isFalse);
      api.known = '';
      final sql = await db.database;
      await sql.insert('qq_archive', {
        'id': 'out',
        'conversation_id': cid,
        'role': 'assistant',
        'platform_id': 'p',
        'sender': 'assistant',
        'content': 'hello',
        'received_at': 1002,
        'observed_at': 1002,
      });
      expect(await allowed(), isFalse);
    },
  );

  for (final split in [false, true]) {
    test('confirmed image part only, split=$split', () async {
      api.split = split;
      final caption = split ? '' : '图片配字';
      expect(await allowed(text: caption), isTrue);
      await QqReplyDelivery(api, pause: (_) async {}).send(
        group: true,
        target: 'one',
        messageId: 'request',
        text: '图片配字',
        fileInfo: 'fixture-image',
        current: () async => true,
        beforeSend: () async {},
        sent: (_, __, ___) async {},
        confirmedPart: (seq, content, image, language) async {
          if (image)
            recent.confirmed(
              cid: cid,
              identity: 'current',
              digest: 'abc',
              text: content,
              startedAt: 1000,
            );
        },
      );
      expect(await allowed(text: caption), isFalse);
      expect(await allowed(text: caption, digest: 'other'), isTrue);
      expect(await allowed(text: 'other text'), isTrue);
      expect(await allowed(text: caption, received: 999), isTrue);
      expect(await allowed(text: caption, received: 31001), isTrue);
      expect(await allowed(text: caption, identity: 'after-restore'), isTrue);
      expect(await allowed(text: caption, owner: 1), isTrue);
      expect(
        recent.matches(
          cid: 'other',
          identity: 'current',
          digest: 'abc',
          text: caption,
          receivedAt: 1001,
        ),
        isFalse,
      );
      await db.setSetting(selfKey, jsonEncode('known-bot'));
      expect(await allowed(text: caption), isTrue);
      await db.setSetting(selfKey, '');
      recent.clear();
      expect(await allowed(text: caption), isTrue);
    });
  }
}
