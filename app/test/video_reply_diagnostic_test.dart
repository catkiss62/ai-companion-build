import 'dart:convert';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/diagnostics/video_reply_diagnostic.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
  });
  tearDown(() async => db.closeForTesting());

  test('video reply export distinguishes stages, deduplicates lease polls, and redacts inputs', () async {
    const privateId = 'private-file.mp4';
    final receipt = VideoReplyDiagnostic(db, privateId, receipt: true);
    final read = VideoReplyDiagnostic(db, privateId, receipt: false);
    receipt.mark('queued');
    for (var i = 0; i < 30; i++) {
      receipt.mark('waiting', 'chat_busy');
    }
    receipt.mark('attempt');
    receipt.mark('retry', 'https://private.example/video');
    receipt.mark('stopped', 'attempts_exhausted');
    read.mark('queued');
    read.mark('sent');
    final rows = await VideoReplyDiagnostic.snapshot(db);
    expect(rows.map((r) => r['state']), [
      'queued',
      'waiting',
      'attempt',
      'retry',
      'stopped',
      'queued',
      'sent',
    ]);
    expect(rows.map((r) => r['stage']), [
      ...List.filled(5, 'receipt'),
      'read',
      'read',
    ]);
    expect(rows.map((r) => r['card']).toSet().length, 1);
    expect(rows[1]['reason'], 'chat_busy');
    expect(rows[3]['reason'], 'other');
    expect(rows[4]['reason'], 'attempts_exhausted');
    expect(rows.every((r) => r['at'] is int), isTrue);
    expect(
      await db.getSetting(VideoReplyDiagnostic.settingKey),
      isNot(contains('private')),
    );
  });

  test(
    'report bounds history and sanitizes imported diagnostic rows',
    () async {
      await db.setSetting(
        VideoReplyDiagnostic.settingKey,
        jsonEncode([
          for (var i = 0; i < 40; i++)
            {
              'at': i,
              'card': 'abc123abc123',
              'stage': 'receipt',
              'state': 'stopped',
              'reason': 'private note',
              'title': 'private title',
            },
          {'at': 55, 'card': 'private', 'stage': 'read', 'state': 'sent'},
        ]),
      );
      final rows = await VideoReplyDiagnostic.snapshot(db);
      expect(rows.length, lessThanOrEqualTo(32));
      expect(rows, isNotEmpty);
      expect(jsonEncode(rows), isNot(contains('private')));
      VideoReplyDiagnostic(
        db,
        'a',
        receipt: false,
      ).mark('stopped', '模型选择 WAIT');
      final added = await VideoReplyDiagnostic.snapshot(db);
      expect(added.length, lessThanOrEqualTo(32));
      expect(added.last['reason'], 'model_wait');
      expect(added.last['card'], isNot('abc123abc123'));
    },
  );
}
