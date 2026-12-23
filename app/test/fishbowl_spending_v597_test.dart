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
    }
    await checkSlots(2);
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
    expect(guide, contains('合影留念'));
    expect(guide, contains('店铺预设'));
    expect(guide, contains('自己构思'));
    expect(guide, isNot(contains('点歌')));
    expect(IslandWallet.creationGuide(p, photoGuide: false), isNot(contains('店铺预设')));
    expect((await f.service.diagnostics())['mediaQuotas'], stats);
    f.now = f.now.add(const Duration(seconds: 1));
    final next = await f.store.profile('me', at: f.now);
    expect(IslandStore.mediaDiagnostics(next)['photo'], {
      'limit': 1, 'used': 0, 'left': 1,
    });
  });
}
