import 'package:flutter/services.dart';
import 'overlay_generation_snapshot_test.dart' as auditEntry13;
import 'pet_autonomy_snapshot_test.dart' as auditEntry12;
import 'small_form_presentation_test.dart' as auditEntry11;
import 'room_motion_smoother_test.dart' as auditEntry9;
import 'room_device_motion_render_test.dart' as auditEntry8;
import 'room_depth_background_test.dart' as auditEntry7;
import 'whale_theme_test.dart' as auditEntry6;
import 'whale_controls_v568_test.dart' as auditEntry5;
import 'memory_galaxy_projection_v04257_test.dart' as auditEntry4;
import 'memory_galaxy_button_v04257_test.dart' as auditEntry3;
import 'chat_visuals_test.dart' as auditEntry2;
import 'chat_visual_depth_settings_test.dart' as auditEntry1;
import 'chat_panel_keyboard_test.dart' as auditEntry0;
import 'package:ai_companion_localfirst/core/presentation/app_theme.dart';
import 'package:ai_companion_localfirst/core/relationship/relationship_age.dart';
import 'package:ai_companion_localfirst/features/chat/relationship_horizon.dart';
import 'package:ai_companion_localfirst/widgets/companion_bottom_navigation.dart';
import 'package:ai_companion_localfirst/features/creative/balance_with_spend.dart';
import 'package:ai_companion_localfirst/features/home/memory_galaxy_button.dart';
import 'package:ai_companion_localfirst/core/models/desire_state.dart';
import 'package:ai_companion_localfirst/core/moe/domain/moe_models.dart';
import 'package:ai_companion_localfirst/features/settings/capability_help_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  group('batch7 chat_panel_keyboard',auditEntry0.main);
  group('batch7 chat_visual_depth_settings',auditEntry1.main);
  group('batch7 chat_visuals',auditEntry2.main);
  group('batch7 memory_galaxy_button_v04257',auditEntry3.main);
  group('batch7 memory_galaxy_projection_v04257',auditEntry4.main);
  group('batch7 whale_controls_v568',auditEntry5.main);
  group('batch7 whale_theme',auditEntry6.main);
  group('batch7 room_depth_background',auditEntry7.main);
  group('batch7 room_device_motion_render',auditEntry8.main);
  group('batch7 room_motion_smoother',auditEntry9.main);
  group('batch7 small_form_presentation',auditEntry11.main);
  group('batch7 pet_autonomy_snapshot',auditEntry12.main);
  group('batch7 overlay_generation_snapshot',auditEntry13.main);

  for(final q in [false,true]){
    testWidgets('AUD7 menu dismiss $q',(t)async {
      int index=1,calls=0;
      const channel=MethodChannel('ai_companion/task_navigation');
      final mock=TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      mock.setMockMethodCallHandler(channel,(call)async{if(call.method=='background')calls++;return null;});
      addTearDown(()=>mock.setMockMethodCallHandler(channel,null));
      OverlayEntry? entry;
      await t.pumpWidget(MaterialApp(home: Builder(builder:(context){
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) async {
        if (didPop) return;
        if (MediaQuery.viewInsetsOf(context).bottom > 0) {
          FocusManager.instance.primaryFocus?.unfocus();
          return;
        }
        if (index != 1) {
          index = 1;
          return;
        }
        await const MethodChannel('ai_companion/task_navigation')
            .invokeMethod<void>('background');
      },

      child: Scaffold(body:TextButton(child:const Text('plus'),onPressed:(){
        if(q){
          showGeneralDialog<void>(context:context,barrierDismissible:true,barrierLabel:'close',pageBuilder:(c,_,__)=>const Material(child:Text('tools')));
        }else{
          entry=OverlayEntry(builder:(c)=>Stack(children:[
            Positioned.fill(child:GestureDetector(behavior:HitTestBehavior.translucent,onTap:(){entry?.remove();entry=null;})),
            const Material(child:Text('tools'))]));
          Overlay.of(context,rootOverlay:true).insert(entry!);
        }
      })));
      })));
      await t.tap(find.text('plus'));await t.pumpAndSettle();
      final before=find.text('tools').evaluate().length;
      await t.binding.handlePopRoute();await t.pumpAndSettle();
      final after=find.text('tools').evaluate().length;
      print('AUD7 ui back=dialog$q before=$before after=$after background=$calls');
      entry?.remove();
      await t.pumpWidget(const SizedBox.shrink());
    });
  }
  testWidgets('AUD7 ui keyboard across tabs and drawer', (t) async {
    final focus = FocusNode();
    addTearDown(focus.dispose);
    int active=1;
    Widget app() => MaterialApp(theme: CompanionAppTheme.dark(),
      home: StatefulBuilder(builder:(context,ss)=>Scaffold(
      body: SafeArea(bottom:false,child:IndexedStack(index:active,children:[
        const Text('home'),TickerMode(enabled:active==1,child:Column(children:[
          TextButton(onPressed:() {
            focus.unfocus(disposition:UnfocusDisposition.scope);
            showGeneralDialog<void>(context:context,barrierDismissible:true,barrierLabel:'close',
                pageBuilder:(d,_,__)=>Material(child:TextButton(onPressed:()=>Navigator.pop(d),child:const Text('close'))));
          },child:const Text('sidebar')),
          TextField(focusNode:focus,maxLines:3)])),
        const Text('more')])),
      bottomNavigationBar:CompanionBottomNavigation(selectedIndex:active,
        onDestinationSelected:(value)=>ss(()=>active=value)))));
    await t.pumpWidget(app());
    Future<void> step(String name) async {
      await t.pumpAndSettle();
      final a=focus.hasFocus,b=t.testTextInput.hasAnyClients,c=t.testTextInput.isVisible;
      print('AUD7 ui tab=$name active=$active focus=$a editable=$b keyboard=$c');
    }
    await t.showKeyboard(find.byType(TextField));
    await step('start');
    await t.tap(find.text('sidebar'));await step('drawer');
    await t.tap(find.text('close'));await step('close');
    await t.showKeyboard(find.byType(TextField));
    await t.tap(find.text('更多'));await step('more');
    await t.tap(find.text('聊天'));await step('back');
    await t.pumpWidget(const SizedBox.shrink());
  });
  for(final v in [(320.0,1.0),(320.0,1.5),(360.0,1.0),(393.0,1.3),(412.0,1.0)]){
    testWidgets('AUD7 ui drawer $v',(t)async{
      t.view.devicePixelRatio=1;
      t.view.physicalSize=Size(v.$1,760);
      addTearDown(t.view.resetDevicePixelRatio);
      addTearDown(t.view.resetPhysicalSize);
      final width=(v.$1*.84).clamp(280.0,358.0).toDouble();
      final failures=<String>[];
      final before=FlutterError.onError;
      FlutterError.onError=(d){
        if(d.exceptionAsString().contains('overflowed')){failures.add(d.exceptionAsString().split('\n').first);}
        else{before?.call(d);}
      };
      try{
        for(final amounts in [
          ['DeepSeek 余额：¥35.59','今日：-¥0.03'],
          [r'JEV  $8.7258',r'今日密钥 $0.0861'],
          ['阿里云可用  ¥123.45'],['M Plan  剩余 82%']]){
          var selected=false;
          await t.pumpWidget(MaterialApp(theme:CompanionAppTheme.dark(),home:Scaffold(
            body:MediaQuery(data:MediaQueryData(size:Size(v.$1,760),textScaler:TextScaler.linear(v.$2),disableAnimations:true),
              child:SizedBox(width:width,child:ListView(padding:const EdgeInsets.fromLTRB(18,18,18,28),children:[
                Padding(padding:const EdgeInsets.symmetric(horizontal:2,vertical:12),
                  child:DefaultTextStyle.merge(style:const TextStyle(color:Color(0xffc6bed6),fontSize:13),
                    child:BalanceAmounts(children:[for(final x in amounts) InkWell(onTap:(){},child:Text(x))]))),
                _RelationshipDaysCard(age:RelationshipAge(startedAt:DateTime(2026,8,28),now:DateTime(2026,12,20))),
                _QuickPanelTile(icon:Icons.forum_outlined,title:'鱼缸岛活动窗',subtitle:'活动',onTap:(){selected=true;}),
                MemoryGalaxyButton(onPressed:(){})
              ]))))));
          await t.pump(const Duration(milliseconds:300));
          await t.tap(find.text('鱼缸岛活动窗'));
          await t.pump(const Duration(milliseconds:300));
          final gap=t.getTopLeft(find.text(amounts.last)).dy-t.getTopLeft(find.text(amounts.first)).dy;
          print('AUD7 ui drawer=$v amount='+amounts.first.split(' ').first+' delta=$gap selected=$selected errors=$failures');
          failures.clear();
        }
        await t.pumpWidget(const SizedBox.shrink());
      }finally{FlutterError.onError=before;}
    });
  }

  for (final scale in [1.0, 1.5]) {
    testWidgets('help sections remain readable at 320 dp and scale $scale', (tester) async {
      tester.view.physicalSize = const Size(320, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: const CapabilityHelpPage(),
      ));
      expect(find.text('尚未开放',skipOffstage:false),findsNothing);
      final selfCheck = find.text('让她检查自己的系统');
      final overview = find.textContaining('这里按当前程序实际能力整理');
      expect(tester.getTopLeft(selfCheck).dy, lessThan(tester.getTopLeft(overview).dy));
      // Exercise real expandable sections, including registry-generated lists.
      for (final title in [
        '欲望系统', '动态表达倾向', '普通聊天可调用', '她可自主使用', '模型通道与深度思考', '工作模式',
        '小作品、委托与自主创作', '分享视频', 'QQ 私聊与群聊', '记忆、原文与房间',
        '停止、刷新与卡住时怎么办', '网页、图片与查手机', 'Cedar Toy 游戏厅',
        '本地语音与呈现', '备份、恢复与设备接管', '权限与隐私边界',
        '排查问题时提供什么',
      ]) {
        final heading = find.text(title);
        await tester.scrollUntilVisible(heading, 200,
            scrollable: find.byType(Scrollable).first, maxScrolls: 100);
        Future<void> tapHeading() async {
          await Scrollable.ensureVisible(tester.element(heading), alignment: 0.3);
          await tester.pumpAndSettle();
          expect(heading.hitTestable(), findsOneWidget, reason: title);
          await tester.tap(heading);
          await tester.pumpAndSettle();
        }
        final expansion = ExpansibleController.of(tester.element(heading));
        expect(expansion.isExpanded, isFalse, reason: title);
        await tapHeading();
        expect(expansion.isExpanded, isTrue, reason: title);
        expect(tester.takeException(), isNull, reason: title);
        if (title == '欲望系统' || title == '动态表达倾向') {
          final labels = title == '欲望系统'
              ? DriveKey.values.map((key) => key.zhLabel)
              : MoeAxis.values.map((axis) => axis.label);
          for (final label in labels) {
            expect(find.text(label, skipOffstage: false), findsOneWidget);
          }
        }
        // Collapse before moving on so offscreen retained paragraphs do not
        // conceal a missing section or cause excessive test scrolling.
        await tapHeading();
        expect(expansion.isExpanded, isFalse, reason: title);
      }
    });
  }
}

class _RelationshipDaysCard extends StatelessWidget {
  const _RelationshipDaysCard({required this.age});

  final RelationshipAge age;

  @override
  Widget build(BuildContext context) {
    final start = age.startedAt.toLocal();
    final date =
        '${start.year.toString().padLeft(4, '0')}.'
        '${start.month.toString().padLeft(2, '0')}.'
        '${start.day.toString().padLeft(2, '0')}';
    return RelationshipHorizon(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(15, 15, 10, 15),
        child: FractionallySizedBox(
          alignment: Alignment.centerLeft,
          widthFactor: .58,
          child: FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text.rich(
                  TextSpan(
                    children: [
                      const TextSpan(text: '认识第 '),
                      TextSpan(
                        text: age.dayNumber.toString(),
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 32,
                          letterSpacing: -.7,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const TextSpan(text: ' 天'),
                    ],
                  ),
                  semanticsLabel: '认识第 ${age.dayNumber} 天',
                  style: const TextStyle(
                    color: Color(0xffefe4ff),
                    fontSize: 15,
                    height: 1.18,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                const SizedBox(height: 5),
                Text(
                  '从 $date 开始记录',
                  style: const TextStyle(
                    fontSize: 11.5,
                    color: Color(0xffd5cce6),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _QuickPanelTile extends StatelessWidget {
  const _QuickPanelTile({
    this.icon,
    this.leading,
    required this.title,
    required this.subtitle,
    required this.onTap,
  }) : assert((icon == null) != (leading == null));

  final IconData? icon;
  final Widget? leading;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: subtitle,
    child: ListTile(
      minTileHeight: 48,
      minVerticalPadding: 6,
      minLeadingWidth: 22,
      horizontalTitleGap: 14,
      contentPadding: const EdgeInsets.symmetric(horizontal: 3),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      leading: leading ?? Icon(icon, size: 21, color: const Color(0xffd4beef)),
      title: Text(
        title,
        style: const TextStyle(
          color: Color(0xffefeaf9),
          fontWeight: FontWeight.w500,
          fontSize: 15,
        ),
      ),
      trailing: const Icon(
        Icons.chevron_right_rounded,
        size: 18,
        color: Color(0xff9086a1),
      ),
      onTap: onTap,
    ),
  );
}
