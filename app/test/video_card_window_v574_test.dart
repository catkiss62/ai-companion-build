import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:ai_companion_localfirst/features/video/video_records.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const early = {'id': 'before', 'at': 1};
  const late = {'id': 'after', 'at': 100};
  const saved = VideoCardHistory([late, early], 'initial');

  test('an older archived card and its completed active copy both age out', () {
    for (final active in [null, early]) {
      final cards = saved.visible(
        oldestAt: 50,
        oldestMessageId: 'later',
        current: active,
        pending: false,
      );
      expect(cards, [late]);
    }
    expect(
      saved.visible(
        oldestAt: 110,
        oldestMessageId: 'later',
        current: late,
        pending: false,
      ),
      isEmpty,
    );
    expect(saved.newestFirst, [late, early]);
  });

  test(
    'a share before the very first reply is still visible until it scrolls out',
    () {
      expect(
        saved.visible(
          oldestAt: 2,
          oldestMessageId: 'initial',
          current: null,
          pending: false,
        ),
        [early, late],
      );
      expect(
        saved.visible(
          oldestAt: 100,
          oldestMessageId: 'later',
          current: null,
          pending: false,
        ),
        [late],
      );
    },
  );

  test('a completed first share can precede the first real message', () {
    const opening = VideoCardHistory([early], null);
    final anchored = opening.withFirstMessage('receipt');
    expect(
      anchored.visible(
        oldestAt: 2,
        oldestMessageId: 'receipt',
        current: early,
        pending: false,
      ),
      [early],
    );
    expect(
      anchored
          .withFirstMessage('next')
          .visible(
            oldestAt: 3,
            oldestMessageId: 'next',
            current: early,
            pending: false,
          ),
      isEmpty,
    );
  });

  test(
    'current share is unique and pending work is not cut off by history',
    () {
      final current = {...early, 'current': true};
      expect(
        saved.visible(
          oldestAt: 50,
          oldestMessageId: 'later',
          current: current,
          pending: true,
        ),
        [current, late],
      );
      expect(
        saved.visible(
          oldestAt: 1,
          oldestMessageId: 'initial',
          current: current,
          pending: false,
        ),
        [current, late],
      );
      expect(
        saved.visible(
          oldestAt: null,
          oldestMessageId: null,
          current: current,
          pending: true,
        ),
        [current],
      );
      expect(
        saved.visible(
          oldestAt: null,
          oldestMessageId: null,
          current: null,
          pending: false,
        ),
        isEmpty,
      );
    },
  );
  test(
    'chat windows advance independently of the persistent video archive',
    () async {
      sqfliteFfiInit();
      final db = await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(db.closeForTesting);
      final records = VideoRecords(db);
      final base = DateTime.now().millisecondsSinceEpoch - 100000;
      for (final at in [0, 20, 100]) {
        await records.complete(
          '',
          {
            'id': 'video-$at',
            'at': base + at,
            'source': 'local',
            'title': '片段 $at',
            'note': '',
          },
          [],
          [],
        );
      }
      final batch = (await db.database).batch();
      for (var i = 1; i <= 161; i++) {
        batch.insert(
          'messages',
          ChatMessage(
            id: 'message-$i',
            role: 'assistant',
            content: 'reply',
            createdAt: DateTime.fromMillisecondsSinceEpoch(base + i),
          ).toDb(),
        );
      }
      await batch.commit(noResult: true);
      final history = await records.chatHistory();
      Future<List<String>> visible(int count) async {
        final oldest = (await db.recentMessages(limit: count)).first;
        return history
            .visible(
              oldestAt: oldest.createdAt.millisecondsSinceEpoch,
              oldestMessageId: oldest.id,
              current: null,
              pending: false,
            )
            .map((row) => row['id'] as String)
            .toList();
      }

      expect(await visible(161), ['video-0', 'video-20', 'video-100']);
      expect(await visible(160), ['video-20', 'video-100']);
      expect(await visible(120), ['video-100']);
      expect(await records.list(), hasLength(3));
    },
  );
}
