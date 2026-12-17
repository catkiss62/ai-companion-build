import 'dart:convert';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/diagnostics/model_usage_telemetry.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
  });
  const sample = <String,Object?>{
    'lane':'cedar_background_plan', 'provider':'m_plan', 'reason':'initial',
    'stage':'initial', 'mode':'stream', 'outcome':'timeout', 'attempt':1,
    'request_id':'4fa29723-a091-45ab-bcc2-68f2ffbdf291',
    'at': 1797483563795, 'usage': false, 'elapsed_ms': 1500,
  };

  test('route rows are bounded, ordered, private and never included in token counts', () async {
    const count = ModelUsageTelemetry.routeLimit + 2;
    final start = DateTime.now().millisecondsSinceEpoch;
    for (var i=0; i<count; i++) {
      await ModelUsageTelemetry.recordRoute(db, {...sample, 'at':start+i, 'body':'private-text'});
    }
    final out = await ModelUsageTelemetry.recentRoutes(db);
    expect(out.length,ModelUsageTelemetry.routeLimit);
    expect(out.first['at'],start+2);
    expect(out.last['at'],start+count-1);
    expect(jsonEncode(out),isNot(contains('private-text')));
    final daily = await ModelUsageTelemetry.planDaily(db);
    expect((daily['total'] as Map)['attempts'],0);
    final snap = await db.exportAll();
    final rows = (snap['tables'] as Map)['settings'] as List;
    expect(rows.where((row) => row['key'].toString().startsWith(ModelUsageTelemetry.routePrefix)),isEmpty);
    final raw = await (await db.database).query('settings',columns:['value'],
      where:'key GLOB ?',whereArgs:['${ModelUsageTelemetry.routePrefix}*']);
    expect(raw,hasLength(ModelUsageTelemetry.routeLimit));
    expect(jsonEncode(raw),isNot(contains('private-text')));
  });

  test('corrupt, extra or untrusted fields cannot enter the report', () async {
    const prefix = ModelUsageTelemetry.routePrefix;
    await db.setSetting('${prefix}1', '{');
    await db.setSetting('${prefix}2', jsonEncode({...sample,'lane':'not-a-lane'}));
    await db.setSetting('${prefix}3', jsonEncode({...sample,'message':'do-not-export'}));
    final out = await ModelUsageTelemetry.recentRoutes(db);
    expect(out,hasLength(1));
    expect(out.single,equals(sample));
  });
}
