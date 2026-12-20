import 'room_device_motion_render_test.dart' as auditEntry7;
import 'room_motion_frame_lifecycle_test.dart' as auditEntry6;
import 'chat_composer_tools_test.dart' as auditEntry4;
import 'chat_panel_keyboard_test.dart' as auditEntry3;
import 'chat_tail_follower_test.dart' as auditEntry2;
import 'chat_window_probe_test.dart' as auditEntry1;
import 'chat_display_refresh_test.dart' as auditEntry0;
import 'dart:typed_data';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/features/lens/lens_session.dart';
import 'package:ai_companion_localfirst/features/lens/lens_travel_retry.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  group('batch8 chat_display_refresh',auditEntry0.main);
  group('batch8 chat_window_probe',auditEntry1.main);
  group('batch8 chat_tail_follower',auditEntry2.main);
  group('batch8 chat_panel_keyboard',auditEntry3.main);
  group('batch8 chat_composer_tools',auditEntry4.main);
  group('batch8 room_motion_frame_lifecycle',auditEntry6.main);
  group('batch8 room_device_motion_render',auditEntry7.main);
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  test('随行重试只取一次实时单帧，失败的旧图和拼图不会回放', () async {
    final retry = LensTravelRetry();
    var calls = 0;
    final current = Uint8List.fromList([42]);
    Future<Map<Object?, Object?>> latest() async {
      calls++;
      return {'frame': current};
    }
    final initial = await retry.select({
      'frame': Uint8List.fromList([1]),
      'sheet': Uint8List.fromList([2]),
    }, Duration.zero, latest);
    expect(initial.retryable, isTrue);
    retry.arm(Duration.zero);
    final next = await retry.select({}, const Duration(seconds: 30), latest);
    expect(next.data?['frame'], same(current));
    expect(next.data?['sheet'], isNull);
    expect(next.retryable, isFalse);
    await retry.select(null, const Duration(seconds: 32), latest);
    expect(calls, 1);
  });

  test('无新帧跳过，下次变化可正常采集，取消与超时后不再补取', () async {
    final retry = LensTravelRetry()..arm(Duration.zero);
    const time = Duration(seconds: 31);
    var calls = 0;
    Future<Map<Object?, Object?>?> unavailable() async {
      calls++;
      return null;
    }
    expect((await retry.select({}, time, unavailable)).data, isNull);
    final changed = {'frame': Uint8List.fromList([9])};
    expect((await retry.select(changed, time, unavailable)).data, same(changed));
    retry.arm(Duration.zero);
    expect((await retry.select(changed, time, unavailable)).retryable, isTrue);
    retry.arm(Duration.zero);
    retry.clear();
    await retry.select({}, time, unavailable);
    retry.arm(Duration.zero);
    await retry.select({}, const Duration(seconds: 60), unavailable);
    expect(calls, 1);
  });

  test('刚才那段排除可见互动及其派生，独立静默片段和更早互动保留', () async {
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    const visible = LensTurn('这是什么', '门牌123', '是门牌', keep: true);
    const dependent = LensTurn('', '一二三', '', sources: [visible], keep: true);
    const other = LensTurn('', '风筝', '', keep: true);
    final session = LensSession()
      ..remember(const LensTurn('', '海边', '浪花', keep: true))
      ..remember(visible)
      ..remember(dependent)
      ..remember(other);
    const words = '刚才那段别记';
    // Before recognition, even if the request then fails.
    expect(session.memory.applyExclusion(words), isTrue);
    expect(session.memory.allowsHistory(visible), isFalse);
    expect(session.memory.allowsHistory(dependent), isFalse);
    expect(session.memory.allowsHistory(other), isTrue);
    session.remember(const LensTurn(words, '门牌123', '好的', keep: true));
    expect(session.prompt(''), isNot(contains('门牌')));
    await session.memory.save(db, travel: true);
    final rows = await (await db.database).query('memory_items',
        where: 'source = ?', whereArgs: ['lens']);
    expect(rows, hasLength(2));
    expect(rows.toString(), contains('海边'));
    expect(rows.toString(), contains('风筝'));
  });

  test('没有互动时回落到最新观察，明确说这一帧时也可以排除静默画面', () {
    const silent = LensTurn('', '白猫', '', keep: true);
    final only = LensSession()..remember(silent);
    only.memory.applyExclusion('刚才那段别记');
    expect(only.memory.hasMaterial, isFalse);
    const visible = LensTurn('', '黑猫', '黑色', keep: true);
    final mixed = LensSession()
      ..remember(visible)
      ..remember(silent);
    mixed.memory.applyExclusion('这一帧别记');
    expect(mixed.memory.allowsHistory(visible), isTrue);
    expect(mixed.memory.allowsHistory(silent), isFalse);
  });
}
