import 'package:ai_companion_localfirst/core/ai/third_channel_config.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/immersive/immersive_model_selection.dart';
import 'package:ai_companion_localfirst/core/immersive/immersive_room_repository.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:ai_companion_localfirst/features/immersive/immersive_room_page.dart';
import 'package:ai_companion_localfirst/widgets/companion_bottom_navigation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized(); sqfliteFfiInit();
  for(final configured in [false,true]) {
    for(final scale in [1.0,1.6]) {
    testWidgets('phone lobby preserves creation button and model choices: configured=$configured scale=$scale', (tester) async {
      await tester.runAsync(() async {
        final db = await AppDatabase.createForTesting(databaseFactoryFfi);
        final longModel = '[A]glm-5.3-flash-${List.filled(6,'long-model-').join()}1';
        final secure = SecureConfig.forTesting(const FlutterSecureStorage());
        // Match first and third model names. The source must still be visible.
        final third = ThirdChannelConfig(enabled: configured,
          baseUrl: 'https://third.example/v1', apiKey: 'third-test',
          modelName: 'first-model');
        FlutterSecureStorage.setMockInitialValues({'deepseek_api_key':'first-test',
          'chat_api_provider': 'deepseek',
          'third_channel_connection_v1': third.encode(),
          if(configured) 'aiwangyou_gemini_api_key':'second-test',
          if(configured) 'aiwangyou_final_reply_model':longModel});
        await db.setSetting('deepseek_model','first-model');
        if(configured) await db.setSetting('creative_work_model','work-model');
        const setting = ImmersiveModelSelection.settingKey;
        final prior = scale == 1.0 ? null : configured ? 'retired' : 'third';
        if (prior != null) await db.setSetting(setting, prior);
        final picker = find.byKey(const ValueKey('immersive-model-picker'));
        Finder option(String key) => find.byKey(ValueKey('immersive-model-$key'));
        Finder inside(Finder parent, String text) =>
            find.descendant(of: parent, matching: find.text(text));
        Future<void> openMenu() async {
          await tester.tap(picker);
          for (var i = 0; i < 100 && find.text('沉浸房间模型').evaluate().isEmpty; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 20));
            await tester.pump();
          }
          await tester.pumpAndSettle();
          expect(find.text('沉浸房间模型'), findsOneWidget);
        }
        Future<void> choose(String key) async {
          await tester.ensureVisible(option(key));
          await tester.pumpAndSettle();
          await tester.tap(option(key));
          await tester.pumpAndSettle();
          for (var i = 0; i < 100 && await db.getSetting(setting) != key; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 20));
            await tester.pump();
          }
          expect(await db.getSetting(setting), key);
          await tester.pumpAndSettle();
        }
        tester.view.physicalSize=const Size(360,740); tester.view.devicePixelRatio=1;
        addTearDown(tester.view.resetPhysicalSize);addTearDown(tester.view.resetDevicePixelRatio);
        try {
          await tester.pumpWidget(MaterialApp(builder:(context,child)=>MediaQuery(
            data:MediaQuery.of(context).copyWith(textScaler:TextScaler.linear(scale)),child:child!),
            home:ImmersiveRoomLobbyPage(repository:ImmersiveRoomRepository(db),
              secureConfig:secure)));
          final initial = prior == null ? 'first-model' : '所选不可用';
          for(var i=0;i<100&&inside(picker,initial).evaluate().isEmpty;i++) {
            await Future<void>.delayed(const Duration(milliseconds:20));await tester.pump();
          }
          expect(inside(picker, initial), findsOneWidget);
          if (prior == 'third') expect(inside(picker, '第三通道'), findsOneWidget);
          if (prior == null) expect(inside(picker, '第一通道'), findsOneWidget);
          expect(await db.getSetting(setting), prior);
          expect(find.text('新建房间'),findsOneWidget);
          final button = tester.getRect(find.byType(FloatingActionButton));
          final navigation = tester.getRect(find.byType(CompanionBottomNavigation));
          expect(button.bottom, lessThanOrEqualTo(navigation.top));
          expect(button.bottom, greaterThanOrEqualTo(navigation.top - 48));
          final model = tester.getRect(picker);
          final background = tester.getRect(find.text('背景图'));
          expect((model.center.dy - background.center.dy).abs(), lessThan(12));
          expect(background.right, lessThan(model.left));
          if(scale==1.0) {
            expect((model.center.dy-button.center.dy).abs(),lessThan(12));
            expect(model.right,lessThan(button.left));
          } else {
            expect(model.bottom, lessThan(button.top));
          }
          expect(tester.takeException(),isNull);
          await openMenu();
          expect(find.textContaining('失败时不切换'), findsOneWidget);
          expect(find.descendant(of: option('work'),
            matching: find.textContaining('这里使用第一通道')), findsOneWidget);
          if (prior == 'retired') {
            expect(find.text('原选择已失效，请重新选择。'), findsOneWidget);
          }
          final choices = await ImmersiveModelSelection.options(db, secureConfig: secure);
          expect(choices.map((c) => c.source.key), ['first', 'second', 'third', 'work']);
          for (final choice in choices) {
            final tile = option(choice.source.key);
            expect(inside(tile, choice.source.label), findsOneWidget);
            final item = tester.widget<ListTile>(tile);
            expect(item.enabled, choice.available);
            expect(item.selected, choice.available && choice.source.key == (prior ?? 'first'));
            if (!choice.available) {
              expect(item.onTap, isNull);
              expect(choice.unavailableReason, isNotEmpty);
              expect(inside(tile, choice.unavailableReason), findsOneWidget);
            }
          }
          expect(tester.widget<ListTile>(option('second')).enabled, configured);
          expect(tester.widget<ListTile>(option('third')).enabled, configured);
          expect(await db.getSetting(setting), prior);
          if(configured) {
            expect(inside(option('second'),longModel),findsOneWidget);
            await choose('second');
            expect(inside(picker, '第二通道'), findsOneWidget);
            expect(inside(picker,longModel),findsOneWidget);
            final after = tester.getRect(find.byType(FloatingActionButton));
            expect(after.bottom, greaterThanOrEqualTo(navigation.top - 48));
            if(scale==1.0) {
              final selected=tester.getRect(picker);
              expect((selected.center.dy-after.center.dy).abs(),lessThan(12));
              expect(selected.right,lessThan(after.left));
            }
            await openMenu();
            expect(tester.widget<ListTile>(option('second')).selected, isTrue);
            await choose('third');
            expect(inside(picker, '第三通道'), findsOneWidget);
            expect(inside(picker, 'first-model'), findsOneWidget);
            await openMenu();
            expect(tester.widget<ListTile>(option('third')).selected, isTrue);
            expect(tester.widget<ListTile>(option('first')).selected, isFalse);
            await choose('first');
            expect(inside(picker, '第一通道'), findsOneWidget);
          } else {
            if (prior == 'third') {
              expect(find.descendant(of: option('third'),
                matching: find.byIcon(Icons.warning_amber_rounded)), findsOneWidget);
            }
            await choose('work');
            expect(inside(picker, '作品模型'), findsOneWidget);
            expect(inside(picker, 'deepseek-flash'), findsOneWidget);
          }
          expect(tester.takeException(),isNull);
        } finally {
          await tester.pumpWidget(const SizedBox());
          await Future<void>.delayed(const Duration(milliseconds:30));
          await db.closeForTesting();
        }
      });
    });
    }
  }
}
