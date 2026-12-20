import 'qq_singing_portable_scope_test.dart' as auditEntry3;
import 'overlay_generation_snapshot_test.dart' as auditEntry2;
import 'singing_job_lifecycle_test.dart' as auditEntry1;
import 'singing_authority_revision_test.dart' as auditEntry0;
import 'package:ai_companion_localfirst/core/models/desire_state.dart';
import 'package:ai_companion_localfirst/core/moe/domain/moe_models.dart';
import 'package:ai_companion_localfirst/features/settings/capability_help_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  group('batch9 singing_authority_revision',auditEntry0.main);
  group('batch9 singing_job_lifecycle',auditEntry1.main);
  group('batch9 overlay_generation_snapshot',auditEntry2.main);
  group('batch9 qq_singing_portable_scope',auditEntry3.main);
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
