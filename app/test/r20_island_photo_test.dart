import 'dart:convert';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_photo_library.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_photo_vision.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/core/fishbowl/policy/island_policy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Album extends IslandClient {
  final items = <Map<String, dynamic>>[];
  final originals = <String>[];
  @override
  Future<Map<String, dynamic>> read(IslandRead kind, String token) async {
    if (kind != IslandRead.album) throw StateError('unexpected read');
    return {'fish_id': 'f1', 'items': items};
  }
  @override
  Future<List<int>> albumFile(String id, {bool thumb = false}) async {
    originals.add(id);
    return utf8.encode(id);
  }
}

class _Inspect extends IslandPhotoVision {
  _Inspect(AppDatabase db, IslandStore store) : super(db, store: store);
  final kinds = <String>[];
  @override
  Future<String> read({
    required String fish, required List<int> bytes,
    required Future<bool> Function() current, String category = '', bool automatic = false,
  }) async {
    if (!automatic || !await current()) return '';
    kinds.add(category);
    return '水彩，暖色';
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late Database db;
  late AppDatabase app;
  late IslandStore store;
  late IslandService service;
  late IslandPhotoLibrary library;
  late _Album album;
  late _Inspect vision;
  late int epoch;
  final now = DateTime.utc(2026, 12, 24, 5);

  setUp(() async {
    app = await AppDatabase.createForTesting(databaseFactoryFfi);
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath,
      options: OpenDatabaseOptions(singleInstance: false, version: 13,
        onCreate: (db, _) => IslandStore.create(db), onOpen: IslandStore.prepareDsh));
    addTearDown(db.close);
    addTearDown(app.closeForTesting);
    store = IslandStore(open: () async => db);
    await store.save('f1', {'id': 'f1'}, now);
    await store.setEnabled('f1', true);
    album = _Album();
    library = IslandPhotoLibrary(database: app);
    vision = _Inspect(app, store);
    service = IslandService(
      client: album, store: store, clock: () => now,
      readCredential: () async => jsonEncode({'id': 'f1', 'nonce': 'n', 'token': 'fixture'}),
      writeCredential: (_) async {}, eraseCredential: () async {},
    );
    await service.synchronizeLineage(await app.getSetting('runtime_state_epoch_v1') ?? '');
    epoch = (await store.profile('f1', withBudget: false))['epoch'] as int;
  });

  Future<String?> reserve(String id, {String kind = 'art', String? ref}) =>
      service.dshReserve('f1', epoch, id,
        IslandVerdict(payload: const {}, write: true, media: [kind]),
        path: 'photo', ref: ref ?? 'wire_$id', photoBinding: 'n');
  Future<void> timeout(String id) => service.dshSettle('f1', epoch, id,
      outcome: 'pending', receipt: const {'ok': false, 'code': 'timeout'});
  Future<void> accepted(String id) => service.dshSettle('f1', epoch, id,
      outcome: 'confirmed', receipt: {
        'ok': true, 'state': 'making', 'kind': 'photo', 'order_id': id, 'ref': 'wire_$id',
      });
  Map<String, dynamic> printItem(String id, int frame, {String style = 'art'}) => {
    'order_id': id, 'item_id': 'al_${frame.toRadixString(16).padLeft(16, '0')}',
    'kind': 'photo', 'style': style, 'state': 'done', 'paid_by': {'fish_id': 'f1'},
  };
  Future<void> settle({String? refund}) => db.transaction((txn) =>
      IslandStore.mergeMediaOrders(txn, 'f1', {
        'items': album.items,
        if (refund != null) 'given_back': [
          {'order_id': refund, 'kind': 'photo', 'state': 'refunded'},
        ],
      }));
  Future<int> left(String kind) async =>
      (await IslandStore.mediaLeft(db, 'f1', now, '{}'))[kind]!;
  Future<Map> art() async =>
      ((await service.diagnostics())['photoOrdersThisWeek'] as Map)['art'] as Map;

  test('timeout keeps its own slot through retry and late ACK, refund releases only that slot', () async {
    expect(await reserve('A'), isNull);
    expect(await reserve('B'), isNull);
    await timeout('A');
    await timeout('A');
    final pending = await art();
    expect(pending['occupied'], 2);
    expect(pending['byPhase']['unknown'], 1);
    expect(pending['byPhase']['sending'], 1);
    expect(pending['withoutOrderId'], 2);
    expect((await service.photoReviewDiagnostics('f1', 'n'))['byKind'], isEmpty);
    expect(await reserve('A', ref: 'new_wire'), startsWith('重复提交'));
    expect(await reserve('retry', ref: 'wire_A'), startsWith('重复提交'));
    expect(await reserve('C'), isNotNull);
    await accepted('A');
    await timeout('A');
    expect((await art())['byPhase']['making'], 1);
    await accepted('B');
    album.items.addAll([for (var i = 1; i <= 4; i++) printItem('A', i), printItem('B', 5)]);
    await settle();
    await settle();
    expect((await art())['byPhase']['done'], 2);
    expect(await left('art'), 0);
    expect(await db.query('island_media_requests'), hasLength(2));
    await settle(refund: 'A');
    await settle();
    expect(await left('art'), 1);
    expect((await art())['occupied'], 1);
    expect(await reserve('C'), isNull);
  });

  test('late art prints from an existing album page use the same ticket, separate from plain photos', () async {
    // Keep the ordinary unawaited worker off while indexing, then use only
    // the injected inspector. No paid requests or synthetic manual sends.
    await app.setSetting('active_brain', '0');
    expect(await reserve('A'), isNull);
    await accepted('A');
    album.items.add(printItem('A', 1));
    await settle();
    await service.syncIslandPhotos(library: library);
    final first = (await db.query('island_album_inbox')).single;
    expect(first['album'], isNotEmpty);
    expect(await left('art'), 1);
    album.items.addAll([
      printItem('A', 4), printItem('A', 3), printItem('A', 2), printItem('A', 4),
      {...printItem('foreign', 6), 'paid_by': {'fish_id': 'other'}},
    ]);
    await service.resolveChatPhoto(first['album'] as String);
    await service.syncIslandPhotos(library: library);
    final details = (await art())['orders'] as List;
    expect(details.single['deliveredFrames'], 4);
    expect(details.single['review']['tickets'], 4);
    expect(await db.query('island_media_requests'), hasLength(1));
    expect(await db.query('island_media_reports'), isEmpty);
    expect(await reserve('P', kind: 'photo'), isNull);
    await accepted('P');
    album.items.add(printItem('P', 5, style: 'plain'));
    await settle();
    await service.syncIslandPhotos(library: library);
    expect(album.originals, isEmpty);
    expect(await left('photo'), islandQuotas['photo']! - 1);
    expect(await left('art'), 1);
    await app.setSetting('active_brain', '1');
    for (var index = 0; index < 6; index++) {
      await service.reviewIslandPhoto(library: library, vision: vision);
    }
    expect(vision.kinds, unorderedEquals(['art', 'art', 'art', 'art', 'photo']));
    expect(album.originals.toSet(), hasLength(5));
    expect(((await art())['orders'] as List).single['review']['seen'], 4);
    expect(await app.companionAlbumItems(), isEmpty);
  });
}
