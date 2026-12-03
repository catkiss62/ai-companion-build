import 'dart:convert';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/diagnostics/video_sampling_diagnostic.dart';
import 'package:ai_companion_localfirst/features/video/video_records.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  test(
    'exports only numeric native frame timings for recent completed shares',
    () async {
      final db = await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(db.closeForTesting);
      await db.setSetting(
        '${VideoRecords.titles}0000000000000010:local:-:private-id',
        'private title',
      );
      await db.setSetting(
        '${VideoRecords.parts}private-id:000000',
        jsonEncode({
          'note': 'private model reply',
          'source':
              'private speech\n画面采样（毫秒）：777\nmore speech\n画面采样（毫秒）：24400, 26000, 32067\n分镜分页（格数）：3\n原轨显示尺寸：640×360\n分镜页尺寸：1200×720\n候选采样数：128\n未知字段：private',
        }),
      );
      final snapshot = await VideoSamplingDiagnostic.snapshot(db);
      expect(snapshot.single['card'], hasLength(12));
      expect(snapshot.single['windows'], [
        {
          'minute': 0,
          'selectedMs': [24400, 26000, 32067],
          'pageCells': [3],
          'sourceSize': '640×360',
          'pageSizes': '1200×720',
          'candidateCount': 128,
        },
      ]);
      expect(jsonEncode(snapshot), isNot(contains('private')));
    },
  );
}
