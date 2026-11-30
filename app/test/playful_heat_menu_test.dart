import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/personality/playful_form_state.dart';
import 'package:ai_companion_localfirst/widgets/playful_heat_gauge.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('reopened menu offers the opposite explicit action', (tester) async {
    var locked = false;
    final selected = <String>[];
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: StatefulBuilder(
      builder: (_, update) => PlayfulHeatGauge(heat: 9, qForm: false, locked: locked,
        onSelected: (action) {
          selected.add(action);
          update(() => locked = action == 'lock');
        }),
    ))));
    for (final label in ['锁定当前形态', '解锁当前形态', '锁定当前形态']) {
      await tester.tap(find.byType(PlayfulHeatGauge));
      await tester.pumpAndSettle();
      expect(find.text(label), findsOneWidget);
      expect(find.text(locked ? '当前已锁定' : '当前未锁定'), findsOneWidget);
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
    }
    expect(selected, ['lock', 'unlock', 'lock']);
  });

  test('lock and unlock survive reloading either form', () async {
    sqfliteFfiInit();
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    for (final tiny in [false, true]) {
      await db.setSetting(PlayfulFormState.settingKey, PlayfulFormState(qForm: tiny, heat: 9).encode());
      for (final locked in [true, true, false, false]) {
        await PlayfulFormStore(db).lock(locked);
        final state = await PlayfulFormStore(db).load();
        expect([state.locked, state.qForm, state.heat], [locked, tiny, 9]);
      }
    }
  });
}
