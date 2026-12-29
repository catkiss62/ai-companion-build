import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/models/companion_album.dart';
import 'package:ai_companion_localfirst/core/phone/simulated_phone_repository.dart';
import 'package:ai_companion_localfirst/core/storage/companion_album_storage.dart';
import 'package:ai_companion_localfirst/features/phone/simulated_phone_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Storage extends CompanionAlbumStorage {
  _Storage(AppDatabase db, this.root) : super(db: db);
  final Directory root;
  final requests = <String>[];

  @override
  Future<File> fileFor(String relativePath) async {
    requests.add(relativePath);
    return File('${root.path}/$relativePath');
  }
}

class _Repository extends SimulatedPhoneRepository {
  _Repository(super.db, this.storage);
  final _Storage storage;

  @override
  CompanionAlbumStorage get albumStorage => storage;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  setUp(() async => db = await AppDatabase.createForTesting(databaseFactoryFfi));
  tearDown(() async => db.closeForTesting());

  Map<String, Object?> row(String id, {String state = 'saved',
      List<String> tags = const ['memory'], int? saved = 10}) => {
    'id': id, 'source_kind': 'test', 'source_id': id, 'lifecycle_state': state,
    'saved_at': saved, 'created_at': 1, 'updated_at': 1,
    'category': tags.first, 'user_tags_json': jsonEncode(tags), 'unread': 1,
  };

  Future<void> populate(int count) async {
    final batch = (await db.database).batch();
    batch.insert('companion_album_candidates',
        row('old', saved: 1, tags: ['anime','landscape']));
    for (var i = 1; i < count; i++) {
      batch.insert('companion_album_candidates', row('new$i'));
    }
    await batch.commit(noResult: true);
  }

  for (final count in [240, 241, 500]) {
    test('album of $count filters before pagination and acknowledges only visible IDs', () async {
      await populate(count);
      final first = await db.phoneAlbumPage(category: 'all');
      expect(first.total, count);
      expect(first.items, hasLength(36));
      expect(first.hasMore, isTrue);
      expect(await db.companionAlbumUnreadCount(), count);
      await db.markCompanionAlbumRead(first.items.take(3));
      expect(await db.companionAlbumUnreadCount(), count - 3);
      final landscape = await db.phoneAlbumPage(category: 'landscape');
      expect(landscape.total, 1);
      expect(landscape.items.single.id, 'old');
      expect(landscape.items.single.unread, isTrue);
      await db.setCompanionAlbumTags('old', tags: ['sticker']);
      final refreshed = await db.phoneAlbumPage(category: 'landscape', onlyId: 'old');
      expect(refreshed.items, isEmpty);
      expect(refreshed.total, 0);
      expect((await db.phoneAlbumPage(category: 'sticker')).items.single.id, 'old');
    });
  }

  test('ties, unallocated dates, pending delete, new arrivals and changed sources', () async {
    final sql = await db.database;
    for (final id in ['a','b','c','d']) {
      await sql.insert('companion_album_candidates', row(id));
    }
    await sql.insert('companion_album_candidates', row('pending', saved: null, state: 'soft_deleted'));
    await sql.insert('companion_album_candidates', row('hidden')..['nsfw'] = 1);
    await sql.insert('companion_album_candidates', row('gone', state: 'rejected'));
    final first = await db.phoneAlbumPage(category: 'all', limit: 2);
    expect(first.total, 5);
    await sql.insert('companion_album_candidates', row('newer', saved: 20));
    final second = await db.phoneAlbumPage(category: 'all', limit: 2, before: first.items.last);
    final third = await db.phoneAlbumPage(category: 'all', limit: 2, before: second.items.last);
    expect([...first.items,...second.items,...third.items].map((e) => e.id),
        ['d', 'c', 'b', 'a', 'pending']);
    expect(third.items.single.isPendingDelete, isTrue);
    expect(third.hasMore, isFalse);
    await sql.update('companion_album_candidates', {'saved_at': 99}, where: "id='d'");
    await db.markCompanionAlbumRead(first.items);
    expect(await db.companionAlbumUnreadCount(), 5);
    await sql.insert('companion_album_candidates', row('legacy', tags: ['sticker'])
        ..['user_tags_json'] = '[]');
    expect((await db.phoneAlbumPage(category: 'sticker')).items.single.tags, ['sticker']);
  });

  testWidgets('opening the phone album does not clear unread photos below the viewport',
      (tester) async {
    await tester.runAsync(() async {
      await populate(241);
      await tester.pumpWidget(MaterialApp(
        home: AlbumPage(repository: SimulatedPhoneRepository(db)),
      ));
      for (var i = 0; i < 100; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        await tester.pump();
        if (find.text('241 张').evaluate().isNotEmpty &&
            await db.companionAlbumUnreadCount() < 241) break;
      }
      expect(find.text('241 张'), findsOneWidget);
      final unread = await db.companionAlbumUnreadCount();
      expect(unread, greaterThan(241 - 36));
      expect(unread, lessThan(241));
      expect((await db.phoneAlbumPage(category: 'landscape')).items.single.unread, isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });

  for (final hasThumbnail in [true, false]) {
    testWidgets('detail uses a bounded preview, 1px thumbnail present = $hasThumbnail',
        (tester) async {
      final root = Directory.systemTemp.createTempSync('phone-preview-');
      addTearDown(() => root.deleteSync(recursive: true));
      final storage = _Storage(db, root);
      final repo = _Repository(db, storage);
      final item = CompanionAlbumItem.fromDb({
        ...row('photo'), 'thumbnail_path': 'thumb.png', 'original_status': 'stored',
        'original_path': 'full.png', 'width': 1440, 'height': 10000,
      });
      final png = base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=');
      File('${root.path}/full.png').writeAsBytesSync(png);
      if (hasThumbnail) File('${root.path}/thumb.png').writeAsBytesSync(png);
      await tester.runAsync(() async {
        await tester.pumpWidget(MaterialApp(
          home: AlbumDetailPage(item: item, repository: repo),
        ));
        for (var i = 0; i < 100; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
          await tester.pump();
          if (find.byType(Image).evaluate().isNotEmpty) break;
        }
        final image = tester.widget<Image>(find.byType(Image).first);
        final provider = image.image as ResizeImage;
        expect(provider.width, lessThanOrEqualTo(1024));
        expect(provider.height, lessThanOrEqualTo(1024));
        // A 1px preview cannot cover this card. Probe the original even when
        // the preview exists, but keep the preview if the original is no bigger.
        expect(storage.requests, ['thumb.png', 'full.png']);
        final selected = provider.imageProvider as FileImage;
        expect(selected.file.path,
            '${root.path}/${hasThumbnail ? 'thumb.png' : 'full.png'}');
        await tester.tap(find.byType(Image).first);
        for (var i = 0; i < 100 && find.byType(InteractiveViewer).evaluate().isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
          await tester.pump();
        }
        expect(storage.requests.where((p) => p == 'full.png'), hasLength(2));
        expect(find.byType(InteractiveViewer), findsOneWidget);
      });
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
