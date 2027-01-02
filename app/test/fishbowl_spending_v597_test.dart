import 'dart:convert';

import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_coin_ledger.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_wallet.dart';
import 'package:ai_companion_localfirst/core/fishbowl/policy/island_policy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fishbowl_dsh_chat_test.dart' show IslandFixture;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  test('known visual orders only, including a single charge in a turn', () async {
    final f = IslandFixture();
    await f.open();
    final db = await f.store.db;
    Future<Map<String, dynamic>> profile() => f.store.profile('me', at: f.now);
    final epoch = (await profile())['epoch'] as int;
    Future<String> purchase(String name, String category, String op) async {
      final result = await f.service.dshReserve(
        'me',
        epoch,
        name,
        IslandVerdict(
          payload: const {},
          write: true,
          media: [category],
          charge: {
            'kind': 'known',
            'coin': '25',
            'parts': [
              {'op': op, 'coin': '25'},
            ],
          },
        ),
        path: 'turns/$name',
        turnId: name,
        autonomous: true,
      );
      expect(result, isNull);
      final request = (await db.rawQuery(
        "SELECT request FROM island_dsh_ids WHERE fish='me' AND scope='wire' AND value=?",
        [name],
      )).single['request'] as String;
      await db.rawUpdate(
        "UPDATE island_media_requests SET phase='done' WHERE fish='me' AND ref IN "
        "(SELECT value FROM island_dsh_ids WHERE fish='me' AND request=? AND scope='media')",
        [request],
      );
      await IslandCoinLedger.observe(db, 'me', f.now, {
        'turn': request,
        'kind': 'purchase',
        'finalState': 'done',
        'coins': '25',
      });
      return request;
    }

    final photo = await purchase('a', 'art', 'photo');
    await purchase('b', 'paint', 'paint_social');
    await purchase('c', 'song', 'song');
    // An unrelated charge of the same amount with a media slot is ambiguous.
    await purchase('d', 'photo', 'meal');
    var p = await profile();
    expect(p['coinSpent'], '100');
    expect(p['coinVisualEquivalent'], '50');
    expect(p['coinReferenceUsed'], '50');
    expect(p['coinReferenceLeft'], '200');
    expect(p['coinLeft'], '150');
    expect(IslandWallet.allowanceText(p), contains('另计约 50 鲸币'));
    for (var i = 0; i < 2; i++) {
      await IslandCoinLedger.observe(db, 'me', f.now, {
        'turn': photo,
        'kind': 'refund',
        'entryId': 'partial',
        'finalState': 'refund',
        'coins': '10',
      });
    }
    p = await profile();
    expect(p['coinSpent'], '90');
    expect(p['coinVisualEquivalent'], '40');
    expect(p['coinReferenceUsed'], '50');
    expect(IslandCoinLedger.isVisualCharge(['art'], {
      'parts': [
        {'op': 'photo'},
        {'op': 'meal'},
      ],
    }), isFalse);
  });

  test('missing or null legacy leases never free an occupied weekly slot', () async {
    final f = IslandFixture();
    await f.open();
    final db = await f.store.db;
    await f.store.configure('me', 150, {...islandQuotas, 'photo': 4});
    await db.execute('ALTER TABLE island_media_requests DROP COLUMN reserved_until');
    for (final phase in ['reserved', 'sending', 'refunded']) {
      await db.insert('island_media_requests', {
        'fish': 'me',
        'ref': 'legacy_$phase',
        'category': 'photo',
        'phase': phase,
        'week': islandWeek(f.now),
      });
    }
    Future<void> checkSlots(int count) async {
      final profile = await f.store.profile('me', at: f.now);
      expect(IslandStore.mediaDiagnostics(profile)['photo'],
          {'limit': 4, 'used': count, 'left': 4 - count});
      expect(profile['photoPlan']['done'], 0);
    }
    await checkSlots(2);
    expect((await f.store.profile('me', at: f.now))['photoPlan']['undated'], 1);
    await IslandStore.initSpendV9(db);
    await checkSlots(2);
    await db.update('island_media_requests', {
      'reserved_until': f.now.millisecondsSinceEpoch,
    });
    await checkSlots(1);
    await db.update('island_media_requests', {'oid': 'accepted'},
        where: "phase='reserved'");
    await checkSlots(2);
  });

  test('remaining counts follow occupied slots, latest cap and Beijing week', () async {
    final f = IslandFixture();
    await f.open();
    final db = await f.store.db;
    f.now = DateTime.utc(2026, 12, 20, 15, 59, 59);
    await f.store.configure('me', 150, {...islandQuotas, 'photo': 1});
    for (final phase in ['done', 'unknown', 'refused', 'refunded', 'reserved']) {
      await db.insert('island_media_requests', {
        'fish': 'me',
        'ref': 'private_$phase',
        'category': 'photo',
        'phase': phase,
        'week': islandWeek(f.now),
        'reserved_until': f.now.millisecondsSinceEpoch - 1,
      });
    }
    final p = await f.store.profile('me', at: f.now);
    final stats = IslandStore.mediaDiagnostics(p);
    expect(stats.keys, unorderedEquals(islandQuotas.keys));
    expect(stats['photo'], {'limit': 1, 'used': 2, 'left': 0});
    expect(jsonEncode(stats), isNot(contains('private_')));
    final guide = IslandWallet.creationGuide(p, photoGuide: true);
    expect(guide, contains('普通照片0/1次、艺术照片2/2次、定制绘画2/2次'));
    expect(guide, contains('本周还剩1天（含今天）'));
    expect(guide, contains('今天普通照片已用1次'));
    expect(guide, contains('1单待核实'));
    expect(guide, contains('北京时间周一零点重置'));
    expect(guide, contains('拍照和绘画单独计次，仍需实际付费，不占日常消费参考。'));
    expect(guide, isNot(matches('之后几天|抓紧|用完|遇到特别喜欢的场景也可以多拍')));
    expect(guide, isNot(matches('每天最多|每日上限|每天限')));
    expect(guide, contains('合影留念'));
    expect(guide, contains('店铺预设'));
    expect(guide, contains('自己构思'));
    expect(guide, contains('岛内点歌本机本周剩余2/2次，费用计入日常消费参考。'));
    expect(IslandWallet.creationGuide(p, photoGuide: false), isNot(contains('店铺预设')));
    expect((await f.service.diagnostics())['mediaQuotas'], stats);
    f.now = f.now.add(const Duration(seconds: 1));
    final next = await f.store.profile('me', at: f.now);
    expect(next['photoPlan'], {'daysLeft': 7, 'done': 0});
    final monday = IslandWallet.creationGuide(next, photoGuide: false);
    expect(monday, contains('之后几天'));
    expect(monday, contains('遇到特别喜欢的场景也可以多拍'));
    final exhausted = {...next, 'mediaLeft': {'photo': 0, 'art': 0, 'song': 2}};
    final remaining = IslandWallet.creationGuide(exhausted, photoGuide: false);
    expect(remaining, isNot(contains('之后几天')));
    expect(remaining, contains('岛内点歌本机本周剩余2/2次'));
    expect(IslandStore.mediaDiagnostics(next)['photo'], {
      'limit': 1, 'used': 0, 'left': 1,
    });
  });

  test('one ordinary order with four pictures counts once until refunded', () async {
    final f = IslandFixture();
    await f.open();
    Future<Map<String, dynamic>> profile() => f.store.profile('me', at: f.now);
    final epoch = (await profile())['epoch'] as int;
    expect(
      await f.service.dshReserve(
        'me',
        epoch,
        'studio',
        const IslandVerdict(payload: {}, write: true, media: ['photo']),
        path: 'photo',
        ref: 'photo_ref',
        autonomous: true,
      ),
      isNull,
    );
    expect((await profile())['photoPlan'], {
      'daysLeft': 7, 'done': 0, 'pending': 1,
    });
    Future<void> settle(String state) => f.service.dshSettle(
      'me',
      epoch,
      'studio',
      outcome: 'confirmed',
      receipt: {
        'ok': true,
        'ref': 'photo_ref',
        'order_id': 'photo_1',
        'state': state,
        if (state == 'done') 'pictures': ['a', 'b', 'c', 'd'],
      },
    );
    await settle('making');
    final waiting = IslandWallet.creationGuide(await profile(), photoGuide: false);
    expect(waiting, contains('今天普通照片已用0次'));
    expect(waiting, contains('另有1单制作中'));
    await settle('done');
    await settle('done');
    final done = await profile();
    expect(done['photoPlan'], {'daysLeft': 7, 'done': 1});
    expect(done['mediaLeft']['photo'], 4);
    await settle('refunded');
    final refunded = await profile();
    expect(refunded['photoPlan'], {'daysLeft': 7, 'done': 0});
    expect(refunded['mediaLeft']['photo'], 5);
  });

  test('weekly report counts holds by phase, omits stale leases and never prints identifiers', () async {
    final f = IslandFixture();
    await f.open();
    final db = await f.store.db;
    final now = f.now.millisecondsSinceEpoch;
    for (final phase in ['reserved', 'sending', 'unknown', 'making', 'done', 'refunded']) {
      await db.insert('island_media_requests', {
        'fish': 'me', 'ref': 'private-ref-$phase', 'category': 'art',
        'week': islandWeek(f.now), 'phase': phase, 'reserved_until': now + 60000,
        if (phase == 'done' || phase == 'making') 'oid': 'private-order-$phase',
      });
    }
    await db.insert('island_media_requests', {
      'fish': 'me', 'ref': 'private-expired', 'category': 'art',
      'week': islandWeek(f.now), 'phase': 'reserved', 'reserved_until': now,
    });
    final report = await f.service.diagnostics();
    final weekly = report['photoOrdersThisWeek'] as Map;
    final art = weekly['art'] as Map;
    expect(art['occupied'], 5);
    expect(art['occupied'], (report['mediaQuotas'] as Map)['art']['used']);
    expect(art['byPhase'], {'reserved': 1, 'sending': 1, 'unknown': 1, 'making': 1, 'done': 1});
    expect(art['withoutOrderId'], 3);
    expect(jsonEncode(weekly), isNot(contains('private-')));
    f.now = f.now.add(const Duration(days: 7));
    final next = (await f.service.diagnostics())['photoOrdersThisWeek'] as Map;
    expect(next['art']['occupied'], 0);
  });

  test('Beijing order day excludes drafts, old deliveries and other fish', () async {
    final f = IslandFixture();
    await f.open();
    final db = await f.store.db;
    f.now = DateTime.utc(2026, 12, 14, 16);
    final at = f.now.millisecondsSinceEpoch;
    for (final (fish, ref, category, phase, time) in <(String, String, String, String, int?)>[
      ('me', 'yesterday', 'photo', 'done', at - 1),
      ('me', 'today', 'photo', 'done', at),
      ('me', 'draft', 'photo', 'reserved', at),
      ('me', 'cancelled', 'photo', 'cancelled', at),
      ('me', 'old', 'photo', 'done', null),
      ('me', 'art', 'art', 'done', at),
      ('me', 'paint', 'paint', 'done', at),
      ('other', 'today', 'photo', 'done', at),
    ]) {
      await db.insert('island_media_requests', {
        'fish': fish,
        'ref': ref,
        'category': category,
        'phase': phase,
        'week': islandWeek(f.now),
        if (time != null) 'reserved_until': time + 60000,
      });
    }
    final p = await f.store.profile('me', at: f.now);
    expect(p['mediaLeft']['photo'], 1);
    expect(p['photoPlan'], {'daysLeft': 6, 'done': 1, 'undated': 1});
    final guide = IslandWallet.creationGuide(p, photoGuide: false);
    expect(guide, contains('本周另有1单普通照片下单时间不明'));
    expect(guide, isNot(contains('yesterday')));
    final light = await f.store.profile('me', withBudget: false);
    expect(light.containsKey('photoPlan'), isFalse);
  });
}
