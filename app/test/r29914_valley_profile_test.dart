import 'dart:async';
import 'dart:io';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/personality/personality_catalog.dart';
import 'package:ai_companion_localfirst/features/valley/valley_settings_launch.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  const root = 'android/app/src/main';
  String kotlin(String file) => File(
    '$root/kotlin/com/aicompanion/localfirst/$file.kt',
  ).readAsStringSync();
  final provider = kotlin('ValleyProfileProvider');
  final sql = provider.split('const val TRAITS = """').last.split('"""').first;

  test('preview and settings alias require the pinned Valley permission', () {
    final manifest = File('$root/AndroidManifest.xml').readAsStringSync();
    const permission = 'com.aicompanion.localfirst.permission.VALLEY_DECIDE';
    final entry = RegExp(
      r'<provider\s[^>]*\.ValleyProfileProvider"[^>]*>',
    ).firstMatch(manifest)!.group(0)!;
    final alias = RegExp(
      r'<activity-alias\s[^>]*\.ValleyLinkSettings"[^>]*>',
    ).firstMatch(manifest)!.group(0)!;
    for (final source in [alias, entry]) {
      expect(source, contains('android:permission="$permission"'));
    }
    expect(alias, contains('android:targetActivity=".MainActivity"'));
    expect(entry, contains('android:grantUriPermissions="false"'));
    expect(
      entry,
      contains(
        'android:authorities="com.aicompanion.localfirst.valley.profile"',
      ),
    );
    expect(
      provider,
      contains('content://com.aicompanion.localfirst.valley.profile/v1/traits'),
    );
    expect(provider, contains('Binder.getCallingUid()'));
    expect(provider, contains('app.trustedValleyCaller(uid)'));
    expect(provider, contains('SQLiteDatabase.OPEN_READONLY'));
    expect(provider, contains('app.getDatabasePath("${AppDatabase.dbName}")'));
    expect(
      provider,
      contains(
        'projection != null || selection != null || selectionArgs != null || sortOrder != null',
      ),
    );
    expect(
      'throw UnsupportedOperationException()'.allMatches(provider),
      hasLength(3),
    );
    final bridge = kotlin('ValleyDecisionService');
    expect(bridge, contains('trustedValleyCaller(uid)'));
    expect(bridge, contains('trustedValleyCaller(p.uid)'));
    final activity = kotlin('MainActivity');
    expect(
      activity,
      contains('captureValleySettings(intent, savedInstanceState != null)'),
    );
    expect(activity, contains('if (captureValleySettings(intent))'));
    expect(
      activity,
      contains(
        'alias.className == "com.aicompanion.localfirst.ValleyLinkSettings"',
      ),
    );
    expect(activity, contains('Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY'));
    expect(activity, contains('bridge?.notifyOpenChatLaunch(intent)'));
  });

  test(
    'native read-only projection agrees with adopted decision options and ignores private data',
    () async {
      final app = await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(app.closeForTesting);
      final db = await app.database;
      const natural = '你有自己的主见和好恶，可以好奇、开玩笑，也会有只想安静待着的时候。';
      const relationship = '玩家是与你长期相伴的用户。';
      final decision = File(
        'lib/core/valley/valley_decision.dart',
      ).readAsStringSync();
      expect(decision, contains(natural));
      expect(decision, contains(relationship));
      expect(
        decision,
        contains("PersonalityCatalog.base(settings['personality_base_key']"),
      );
      expect(
        decision,
        contains(
          "PersonalityCatalog.posture(settings['personality_posture_key']",
        ),
      );
      await app.setSetting('profile_note', '不能外发的内容');
      for (final base in [
        PersonalityCatalog.noneOption,
        ...PersonalityCatalog.bases,
      ]) {
        for (final posture in [
          PersonalityCatalog.noneOption,
          ...PersonalityCatalog.postures,
        ]) {
          await app.setSetting('personality_base_key', base.key);
          await app.setSetting('personality_posture_key', posture.key);
          final row = (await db.rawQuery(sql)).single;
          expect(row, {
            'base': base.key == 'none'
                ? '自然 · $natural'
                : '${base.label} · ${base.description}',
            'posture': posture.key == 'none'
                ? '未额外指定 · $relationship'
                : '${posture.label} · ${posture.description}',
          });
          for (final text in row.values.cast<String>()) {
            expect(text, isNot(contains('\n')));
            expect(text.length, inInclusiveRange(1, 64));
          }
        }
      }
      await app.setSetting('personality_base_key', 'private-value');
      await app.setSetting('personality_posture_key', 'private-value');
      expect((await db.rawQuery(sql)).single, {
        'base': '自然 · $natural',
        'posture': '未额外指定 · $relationship',
      });
      for (final (key, blocked, allowed) in [
        ('active_brain', '0', '1'),
        ('transfer_lock', '1', '0'),
        ('snapshot_recovery_pending_v1', 'pending', ''),
      ]) {
        await app.setSetting(key, blocked);
        expect(await db.rawQuery(sql), isEmpty);
        await app.setSetting(key, allowed);
        expect(await db.rawQuery(sql), hasLength(1));
      }
      await db.delete('settings', where: "key = 'personality_posture_key'");
      expect(await db.rawQuery(sql), isEmpty);
    },
  );

  testWidgets(
    'explicit Valley navigation is single-use and preserves the existing stack',
    (tester) async {
      const channel = MethodChannel('ai_companion/task_navigation');
      final messenger = tester.binding.defaultBinaryMessenger;
      var pending = false;
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'consumeValleySettings');
        expect(call.arguments, isNull);
        final result = pending;
        pending = false;
        return result;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      late BuildContext home;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) {
              home = context;
              return const Text('home');
            },
          ),
        ),
      );
      final entry = ValleySettingsLaunch((_) => const Text('link'));
      await entry.consume(home);
      expect(find.text('home'), findsOneWidget);
      for (final warm in [false, true]) {
        if (warm) {
          unawaited(
            Navigator.of(home).push(
              MaterialPageRoute<void>(builder: (_) => const Text('draft')),
            ),
          );
          await tester.pumpAndSettle();
        }
        for (var i = 0; i < 2; i++) {
          pending = true;
          unawaited(entry.consume(home));
          await tester.pumpAndSettle();
          expect(find.text('link'), findsOneWidget);
        }
        Navigator.of(home).pop();
        await tester.pumpAndSettle();
        await entry.consume(home);
        await tester.pumpAndSettle();
        expect(find.text(warm ? 'draft' : 'home'), findsOneWidget);
        expect(find.text('link'), findsNothing);
      }
    },
  );
}
