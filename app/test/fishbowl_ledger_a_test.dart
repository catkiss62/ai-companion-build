import 'dart:convert';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'support/dsh_events.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_coin_ledger.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/core/fishbowl/policy/island_policy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late Database db;
  late IslandStore store;
  late IslandService service;
  late DateTime now;
  late int epoch;
  Future<Map<String, dynamic>> profile() => store.profile('f', at: now);
  setUp(() async {
    now = DateTime.utc(2026, 12, 13, 11);
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 13,
        onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    store = IslandStore(open: () async => db);
    service = IslandService(
      store: store,
      client: IslandClient(),
      clock: () => now,
      readCredential: () async => '{"id":"f","token":"offline","nonce":"n"}',
      writeCredential: (_) async {},
      eraseCredential: () async {},
    );
    await store.save('f', {
      'id': 'f',
      'coinRate': '0.004',
      'coinBalance': '900',
    }, now);
    await store.setEnabled('f', true);
    await store.autonomy('f', true);
    epoch = (await profile())['epoch'];
  });
  tearDown(() async => db.close());

  Future<String?> reserve(
    String effect, {
    String? ref,
    String? turn,
    String path = 'isle/act',
    int? expiresMs,
    List<String> media = const [],
    Map<String, Object?>? charge,
    bool autonomous = false,
  }) => service.dshReserve(
    'f',
    epoch,
    effect,
    IslandVerdict(payload: const {}, write: true, media: media, charge: charge),
    path: path,
    expiresMs: expiresMs,
    ref: ref,
    turnId: turn,
    autonomous: autonomous,
  );
  Future<void> settle(
    String effect,
    String outcome, [
    Map<String, dynamic> receipt = const {},
  ]) =>
      service.dshSettle('f', epoch, effect, outcome: outcome, receipt: receipt);
  Future<int> left(String category) async =>
      (await profile())['mediaLeft'][category];
  const known = {'kind': 'known', 'coin': '100.01'};
  const open = {'kind': 'open'};


  for(final mode in ['timeout','nestedTimeout','duplicate','unknown','unavailable','quote','refusal','pendingFlag','ackLateNo','ackLateYes','charged','chargedLate','mixed']){
    test('AUD6 settlement $mode',() async {
      const ref='audit_order';
      const charged={'state':'done','ok':true,'spent_coin':'65','receipt_id':'receipt_a6'};
      const denial={'ok':false,'code':'WORLD_REFUSED'};
      await reserve('a6',ref:ref,charge:known);
      final row=<String,dynamic>{
        'ref':ref,
        if(mode=='timeout')...{'ok':false,'code':'timeout'}
        else if(mode=='refusal')...denial
        else if(mode=='quote')...{'ok':true,'code':'quoted','amount_coin':20,'paid':false}
        else if(mode.startsWith('ack'))...{'ok':true,'receipt_id':'receipt_a6'}
        else if(mode=='charged')...charged
        else if(mode=='chargedLate')...{'ok':false,'code':'timeout'}
        else ...{'ok':true,'receipts':[
          if(mode=='mixed')charged else
            {'ok':false,'code':mode=='nestedTimeout'?'timeout':mode,if(mode=='pendingFlag')'receipt_pending':true},
          denial,
        ]},
      };
      final result=mode.startsWith('ack')||mode=='charged'?'confirmed':
        mode=='mixed'||mode=='chargedLate'?'pending':mode=='quote'?'quoted':'refused';
      await settle('a6',result,row);
      final initial=(await db.query('island_dsh_effects')).first['phase'];
      if(mode=='ackLateNo')await settle('a6','refused',{'ref':ref,...denial,'receipt_id':'receipt_a6'});
      if(mode=='ackLateYes'||mode=='chargedLate'||mode=='charged'){
        await settle('a6','confirmed',{'ref':ref,...charged});
        await settle('a6','confirmed',{'ref':ref,...charged});
      }
      final current=await profile();
      final phase=(await db.query('island_dsh_effects')).first['phase'];
      final retry=await reserve('a6',ref:'new_ref',charge:known);
      print('AUD6 money settle=$mode from=$initial to=$phase paid=${current["coinSpent"]} pending=${current["coinPending"]} retryAllowed=${retry==null}');
    });
  }
  for(final mode in ['idle','walk','act','door_join','zero','late','nonzero','refused','timedOut']){
    test('AUD6 wallet read frequency $mode',() async {
      var reads=0;
      final wallet=IslandService(store:store,readCredential:service.readCredential,
        writeCredential:service.writeCredential,eraseCredential:service.eraseCredential,clock:()=>now,
        client:IslandClient(open:()=>MockClient((request)async{
          final path=request.url.pathSegments.last;
          if(path=='spending')reads++;
          return http.Response.bytes(utf8.encode(jsonEncode({'ok':true,'fish_id':'f','currency':'CNY','items':[]})),200);
        })));
      final verdict=IslandPolicy.evaluate('wire','isle/act',{'world':{'do':mode=='walk'||mode=='door_join'?mode:'act','what':'吃鱼面','go':'港口','stay':15}});
      if(mode!='idle'){
        await reserve('tick',ref:'tick_ref',charge:mode=='timedOut'?known:verdict.charge);
        if(mode=='refused'){
          await settle('tick','refused',{'ok':false,'code':'WORLD_REFUSED'});
        }else if(mode=='timedOut'){
          await settle('tick','pending');
        }else{
          await settle('tick','confirmed',{'ok':true,'state':'done','ref':'tick_ref',
            if(mode=='zero')'spent_coin':'0',
            if(mode=='nonzero')'spent_coin':'25'});
        }
      }
      final initial=await profile();
      final counts=<int>[];
      for(var i=0;i<=12;i++){
        if(i==5 && mode=='late')await settle('tick','confirmed',{'ok':true,'state':'done','ref':'tick_ref','spent_coin':'25'});
        await wallet.syncIslandWallet();
        if(i.isEven) counts.add(reads);
        now=now.add(const Duration(seconds:30));
      }
      final result=await profile();
      final rows=await db.query('island_coin_orders');
      print('AUD6 money tick=$mode observe=${verdict.charge?["receiptOnly"]} order=${rows.map((r)=>[r["kind"],r["phase"]]).toList()} online=${wallet.dshOnline} pending=${initial["coinPending"]} reads=$counts paid=${result["coinSpent"]}');
    });
  }
  for(final mode in ['same','differentStamp','entryId','bill','later','duplicate','distinct','partial','over']){
    test('AUD6 charges $mode',() async {
      await reserve('first',ref:'r0',charge:open);
      final cost=mode=='over'?285:95;
      final receipt={'ref':'r0','receipt_id':'r_id','state':'done','ok':true,'spent_coin':cost};
      await settle('first','confirmed',receipt);
      await settle('first','confirmed',receipt);
      final before=await profile();
      now=now.add(const Duration(seconds:65));
      if(mode=='over'||mode=='duplicate'||mode=='distinct'){
        final status=await reserve(mode=='duplicate'?'first':'second',ref:mode=='duplicate'?'r0':'r1',charge:known);
        if(status==null)await settle('second','confirmed',{...receipt,'ref':'r1','receipt_id':'second_id','spent_coin':95});
      }else{
        for(var i=0;i<2;i++){
          final ts=now.millisecondsSinceEpoch+(mode=='differentStamp'?i*1000:0);
          if(mode=='later' && i==1) now=now.add(const Duration(days:1));
          if(mode=='bill'&&i==1){
            await IslandCoinLedger.sync(db,'f',now,{'coinStatementFish':'f','coinHistory':[{
              'kind':'refund','finalState':'refund','coins':'15','receipt':'r_id','at':ts,'entryId':'bill_id'
            }]});
          }else if(mode!='partial'||i==0){
            await settle('first','confirmed',{'ref':'r0','receipt_id':'r_id','state':'refunded','ok':true,
              'spent_coin':15,if(mode!='same')'ts':ts,if(mode=='entryId')'entry_id':'one'});
          }
          now=now.add(const Duration(seconds:1));
        }
      }
      final current=await profile();
      final earlier=await IslandCoinLedger.summary(db,'f',DateTime.utc(2026,12,13,11));
      print('AUD6 money payment=$mode before=${before["coinSpent"]} net=${current["coinSpent"]} day1=${earlier["coinSpent"]} ref=${current["coinReferenceUsed"]} over=${current["coinReferenceOver"]} rows=${(await db.query("island_coin_entries")).length}');
    });
  }
  test('new DSH activities, racing callbacks and official ref dedup', () async {
    final results = await Future.wait([
      reserve('A私聊原话', ref: 'r1', charge: known),
      reserve('A私聊原话', ref: 'r2', charge: known),
    ]);
    expect(results.where((v) => v == null), hasLength(1));
    expect((await profile())['coinLeft'], '149.99');
    expect(
      (await db.query('island_dsh_effects')).toString(),
      isNot(contains('私聊原话')),
    );
    final ref = results.first == null ? 'r1' : 'r2';
    expect(await reserve('other', ref: ref), startsWith('重复提交'));
    await settle('A私聊原话', 'pending');
    expect(await reserve('A私聊原话'), startsWith('重复提交'));
    expect(await reserve('same-price', charge: known), isNull);
    expect(await reserve('over', charge: known), isNull);
    expect((await profile())['coinReferenceUsed'], '0');
    expect((await profile())['coinPending'], 3);
    expect(await db.query('island_turns'), isEmpty);
  });

  test(
    'unknown cost is submitted, final overage counts once, exchange does not reset it',
    () async {
      expect(await reserve('new', turn: 't', charge: open), isNull);
      await settle('new', 'confirmed', {
        'ok': true,
        'receipt_id': 'rc',
        'turn_id': 't',
      });
      expect((await profile())['coinPending'], 1);
      await IslandCoinLedger.observe(db, 'f', now, {
        'kind': 'purchase',
        'finalState': 'done',
        'receipt': 'rc',
        'coins': '270',
      });
      await settle('new', 'confirmed', {
        'ok': true,
        'state': 'done',
        'receipt_id': 'rc',
        'turn_id': 't',
        'spent_coin': '270',
      });
      await IslandCoinLedger.observe(db, 'f', now, {
        'kind': 'exchange',
        'finalState': 'done',
        'coins': '1000',
        'yuan': '4',
      });
      final f = await profile();
      expect(f['coinSpent'], '270');
      expect(f['coinLeft'], '0');
      expect(await reserve('another', charge: open), isNull);
      expect(f['coinReferenceOver'], '20');
      expect(await reserve('free'), isNull);
      await IslandCoinLedger.observe(db, 'f', now, {
        'kind': 'refund',
        'finalState': 'refund',
        'receipt': 'rc',
        'coins': '30',
      });
      expect((await profile())['coinLeft'], '10');
    },
  );

  test(
    'ordinary multi-station line items settle separately or as a total',
    () async {
      expect(
        await reserve(
          'trip',
          turn: 'route',
          charge: const {
            'kind': 'known',
            'coin': '50',
            'parts': [
              {'op': 'new_service_1', 'coin': '20'},
              {'op': 'new_service_2', 'coin': '30'},
            ],
          },
        ),
        isNull,
      );
      expect((await profile())['coinLeft'], '200');
      await settle('trip', 'confirmed', {
        'ok': true,
        'receipts': [
          {'state': 'done', 'ok': true, 'receipt_id': 's1', 'spent_coin': '15'},
          {'state': 'done', 'ok': true, 'receipt_id': 's2', 'spent_coin': '25'},
        ],
      });
      expect((await profile())['coinSpent'], '40');
      expect((await profile())['coinLeft'], '210');
      await IslandCoinLedger.observe(db, 'f', now, {
        'kind': 'purchase',
        'finalState': 'done',
        'turn': 'route',
        'routeTotal': true,
        'coins': '40',
      });
      expect((await profile())['coinSpent'], '40');
      await IslandCoinLedger.observe(db, 'f', now, {
        'kind': 'refund',
        'finalState': 'refund',
        'receipt': 's2',
        'coins': '8',
      });
      expect((await profile())['coinSpent'], '32');
    },
  );

  test(
    'only explicit refusal releases a slot and enables one ref-changing fallback',
    () async {
      expect(
        await reserve('studio', ref: 'r', charge: known, media: ['art']),
        isNull,
      );
      await settle('studio', 'pending', {'ok': false, 'code': 'timeout'});
      expect(await left('art'), 1);
      expect(
        await reserve('studio', ref: 'r_plain', charge: known, media: ['art']),
        isNotNull,
      );
      await settle('studio', 'refused', {'ok': false, 'code': 'refused'});
      expect(await left('art'), 2);
      expect((await profile())['coinLeft'], '250');
      expect(
        await reserve('studio', ref: 'r_plain', charge: known, media: ['art']),
        isNull,
      );
      await settle('studio', 'confirmed', {
        'ref': 'r_plain',
        'ok': true,
        'order_id': 'O',
        'state': 'done',
        'style': 'art',
        'spent_coin': '80',
      });
      expect(await left('art'), 1);
      expect((await profile())['coinLeft'], '170');
      await settle('studio', 'refused');
      expect(await left('art'), 1);
      expect(await reserve('studio', ref: 'r_again'), isNotNull);
      await store.save(
        'f',
        {'id': 'f'},
        now,
        album: {
          'items': [
            {
              'order_id': 'O',
              'ref': 'r_plain',
              'state': 'done',
              'style': 'art',
              'kind': 'photo',
            },
          ],
        },
      );
      expect(await left('art'), 1);
      expect((await store.orderCounts('f', now)).single['state'], 'done');
    },
  );

  test(
    'device quotas and existing orders persist. Album associates a non-legacy ref',
    () async {
      await store.configure('f', 100, {...islandQuotas, 'photo': 2, 'song': 0});
      epoch = (await profile())['epoch'];
      await db.insert('island_media_requests', {
        'fish': 'f',
        'ref': 'old_request',
        'oid': 'old',
        'category': 'photo',
        'phase': 'done',
        'week': islandWeek(now),
      });
      await db.insert('media_orders', {
        'fish': 'f',
        'oid': 'old',
        'state': 'done',
        'category': 'photo',
        'week': islandWeek(now),
      });
      await IslandCoinLedger.createEffects(db);
      expect(await left('photo'), 1);
      expect(
        await reserve('too-many', media: ['photo', 'photo'], charge: known),
        isNotNull,
      );
      expect(await reserve('song', media: ['song'], charge: known), isNotNull);
      expect((await profile())['coinLeft'], '250');
      expect(await reserve('post', ref: 'new_ref', media: ['photo']), isNull);
      expect(await reserve('trip', media: ['photo']), isNotNull);
      expect(await reserve('reuse'), isNull);
      await store.save(
        'f',
        {'id': 'f'},
        now,
        album: {
          'items': [
            {
              'order_id': 'album_order',
              'ref': 'new_ref',
              'kind': 'photo',
              'state': 'done',
              'style': 'plain',
            },
          ],
        },
      );
      expect(await db.query('media_orders'), hasLength(2));
      expect(await left('photo'), 0);
      await store.save(
        'f',
        {'id': 'f'},
        now,
        album: {
          'given_back': [
            {'order_id': 'album_order', 'kind': 'photo', 'state': 'refunded'},
          ],
        },
      );
      expect(await left('photo'), 1);
    },
  );

  test(
    'binding generation, disable and re-enable do not reopen submitted messages',
    () async {
      expect(await reserve('dm1'), isNull);
      await settle('dm1', 'pending');
      expect(await reserve('dm2'), isNull);
      await settle('dm2', 'cancelled');
      expect(await reserve('dm2'), isNull);
      await store.setEnabled('f', false);
      expect(await reserve('disabled'), isNotNull);
      await store.setEnabled('f', true);
      expect(await reserve('stale'), isNotNull);
      epoch = (await profile())['epoch'];
      expect(await reserve('dm1'), isNotNull);
      expect(await reserve('autonomous', autonomous: true), isNotNull);
      expect(await reserve('owner'), isNull);
    },
  );
  test(
    'expired and previously sent old turns cannot be submitted on upgrade',
    () async {
      final at = now.millisecondsSinceEpoch;
      expect(await reserve('expired', expiresMs: at, charge: known), isNotNull);
      await db.insert('island_turns', {
        'fish': 'f',
        'turn': 'turn_v13',
        'answer': '{}',
        'expires': at + 90000,
        'sent': 1,
      });
      expect(await reserve('import', turn: 'turn_v13'), startsWith('重复提交'));
      expect((await profile())['coinPending'], 0);
      expect(await db.query('island_dsh_effects'), isEmpty);
    },
  );

  test('a refused station releases only its own reservation', () async {
    expect(
      await reserve(
        'mixed',
        turn: 'route',
        charge: const {
          'kind': 'known',
          'coin': '120',
          'parts': [
            {'coin': '80'},
            {'coin': '40'},
          ],
        },
      ),
      isNull,
    );
    await settle('mixed', 'pending', {
      'receipts': [
        {'receipt_id': 'failed', 'ok': false, 'state': 'refused'},
        {
          'receipt_id': 'accepted',
          'ok': true,
          'state': 'done',
          'spent_coin': '37',
        },
      ],
    });
    expect((await profile())['coinSpent'], '37');
    expect((await profile())['coinLeft'], '213');
    expect(await reserve('mixed'), startsWith('重复提交'));
  });

  test(
    'a ticket quote and coin add-on share one budget. A paid album can be the final receipt',
    () async {
      const quote = {
        'kind': 'known',
        'coin': '10',
        'yuan': '0.25',
        'additiveYuan': true,
      };
      expect(
        await reserve(
          'm',
          path: 'photo',
          media: ['photo'],
          ref: 'dsh_ref',
          charge: quote,
        ),
        isNull,
      );
      await settle('m', 'confirmed', {
        'ref': 'dsh_ref',
        'state': 'making',
        'ok': true,
        'order_id': 'o1',
      });
      expect((await profile())['coinLeft'], '177.5');
      expect((await service.pendingMediaOrders('n')).single.orderId, 'o1');
      expect(await store.heldMicros('f'), 250000);
      await store.save(
        'f',
        {'id': 'f'},
        now,
        album: {
          'items': [
            {
              'kind': 'photo',
              'state': 'done',
              'ref': 'dsh_ref',
              'order_id': 'o1',
              'price_yuan': '0.24',
              'studio': {'fee': 6},
              'paid_by': {'fish_id': 'f'},
            },
          ],
        },
      );
      expect((await profile())['coinSpent'], '6');
      expect((await profile())['coinLeft'], '184');
      expect((await profile())['coinReferenceUsed'], '0');
      expect((await profile())['coinVisualEquivalent'], '66');
      expect((await profile())['coinReferenceLeft'], '250');
      expect(await store.heldMicros('f'), 0);
      expect(await service.pendingMediaOrders('n'), isEmpty);
      await store.save(
        'f',
        {'id': 'f'},
        now,
        album: {
          'given_back': [
            {'order_id': 'o1', 'kind': 'photo', 'state': 'refunded'},
          ],
        },
      );
      expect((await profile())['coinLeft'], '250');
      expect(await left('photo'), 5);
      expect((await profile())['coinVisualEquivalent'], isNull);
    },
  );

  test(
    'nested outing ticket is not a photo. Same-kind generation IDs stay distinct on replay',
    () async {
      expect(
        await reserve('out', turn: 'ot', media: ['photo', 'photo', 'photo']),
        isNull,
      );
      await settle('out', 'confirmed', {
        'ok': true,
        'state': 'done',
        'action': 'trip',
        'order_id': 'trip01',
      });
      expect(
        (await db.query(
          'island_media_requests',
        )).every((r) => r['oid'] == null),
        isTrue,
      );
      final receipt = {
        'ok': true,
        'turn_id': 'ot',
        'orders': [
          for (final id in ['A', 'B', 'C'])
            {'kind': 'photo', 'order_id': id, 'state': 'done'},
        ],
      };
      await settle('out', 'confirmed', receipt);
      await settle('out', 'confirmed', receipt);
      expect(await left('photo'), 2);
      expect(
        (await db.query('media_orders')).map((m) => m['oid']),
        unorderedEquals(['A', 'B', 'C']),
      );
    },
  );
  test(
    'opening v13 twice clears obsolete drafts but keeps sent payments and original limits',
    () async {
      await db.execute('DROP TABLE island_dsh_ids');
      await db.execute('DROP TABLE island_dsh_effects');
      await store.configure('f', 65, {...islandQuotas, 'photo': 2});
      for (final staged in [true, false]) {
        final ref = staged ? 'draft' : 'live';
        await db.insert('island_media_requests', {
          'fish': 'f',
          'ref': ref,
          'category': 'photo',
          'week': islandWeek(now),
          'phase': staged ? 'reserved' : 'sending',
        });
        await db.insert('media_orders', {
          'fish': 'f',
          'oid': ref,
          'category': 'photo',
          'week': islandWeek(now),
          'state': 'making',
        });
        await db.insert('island_spend_holds', {
          'fish': 'f',
          'turn': ref,
          'day': '2026-12-13',
          'micros': 100000,
        });
      }
      await IslandStore.prepareDsh(db);
      await IslandStore.prepareDsh(db);
      expect(await left('photo'), 1);
      expect((await profile())['cents'], 65);
      expect(await store.heldMicros('f'), 100000);
      expect((await db.query('media_orders')).single['oid'], 'live');
    },
  );
  test(
    'contradictory refs, stale receipts and another payer cannot close this order',
    () async {
      expect(await reserve('one', charge: known, ref: 'r1'), isNull);
      expect(await reserve('two', charge: known, ref: 'r2'), isNull);
      for (final row in [
        {'ref': 'r2'},
        {'ref': 'r1', '_staleRead': true},
        {
          'ref': 'r1',
          'paid_by': {'fish_id': 'foreign'},
        },
        {'ref': 'r1', 'receipt_pending': true},
      ]) {
        await settle('one', 'confirmed', {
          'state': 'done',
          'ok': true,
          'spent_coin': '2',
          ...row,
        });
        expect((await profile())['coinPending'], 2);
      }
      await settle('one', 'confirmed', {
        'ref': 'r1',
        'ok': true,
        'spent_coin': '12',
      });
      expect((await profile())['coinSpent'], '12');
      expect((await profile())['coinPending'], 1);
    },
  );
  test(
    'a delayed nested media event can settle the matching DSH charge once',
    () async {
      expect(
        await reserve(
          'late',
          ref: 'ref_late',
          path: 'photo',
          media: ['photo'],
          charge: const {'kind': 'known', 'yuan': '0.25'},
        ),
        isNull,
      );
      await settle('late', 'pending');
      final eventService = IslandService(
        store: store,
        readCredential: service.readCredential,
        writeCredential: service.writeCredential,
        eraseCredential: service.eraseCredential,
        clock: () => now,
        client: IslandClient(
          open: () => MockClient((req) async {
            expect(req.method, 'GET');
            expect(req.url.pathSegments.last, 'events');
            return http.Response.bytes(
              utf8.encode(
                jsonEncode({
                  'items': [
                    {
                      'id': 1,
                      'kind': 'media',
                      'ts': now.millisecondsSinceEpoch ~/ 1000,
                      'data': {
                        'what': 'photo_done',
                        'order': {
                          'ref': 'ref_late',
                          'order_id': 'order_late',
                          'kind': 'photo',
                          'price_yuan': '0.20',
                          'paid_by': {'fish_id': 'f'},
                        },
                      },
                    },
                  ],
                  'next': 'a',
                }),
              ),
              200,
            );
          }),
        ),
      );
      for (int i = 0; i < 2; i++) {
        await eventService.syncEventsOnce(alsoReceipts: false);
        expect(await store.heldMicros('f'), 0);
        expect((await profile())['coinLeft'], '200');
        expect((await db.query('media_orders')).single['oid'], 'order_late');
        expect(await left('photo'), 4);
      }
    },
  );
}
