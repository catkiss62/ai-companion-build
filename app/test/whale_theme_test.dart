import 'package:ai_companion_localfirst/core/presentation/app_theme.dart';
import 'package:ai_companion_localfirst/core/presentation/whale_motion.dart';
import 'package:ai_companion_localfirst/features/settings/settings_page.dart';
import 'package:ai_companion_localfirst/widgets/companion_bottom_navigation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('The icon pill and bottom inset work on both tab bars', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(320, 620));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final theme = CompanionAppTheme.dark();
    expect(theme.navigationBarTheme.indicatorShape, isA<StadiumBorder>());
    expect(
      theme.navigationBarTheme.indicatorColor,
      isNot(theme.scaffoldBackgroundColor),
    );
    for (final room in [false, true]) {
      var selected = 1;
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: TextScaler.linear(1.5)),
            child: child!,
          ),
          home: Scaffold(
            body: const SettingsPage(),
            bottomNavigationBar: CompanionBottomNavigation(
              selectedIndex: selected,
              immersive: room,
              onDestinationSelected: (index) => selected = index,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text(room ? '房间' : '聊天'), findsOneWidget);
      final nav = find.byType(NavigationBar);
      expect(
        tester.getSize(nav).height,
        CompanionBottomNavigation.heightOf(tester.element(nav)),
      );
      await tester.tap(find.text('更多'));
      expect(selected, 2);
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('Decorative motion stops off route, off screen or on request', (
    tester,
  ) async {
    final old = WhaleMotion.preference.value;
    addTearDown(() => WhaleMotion.preference.value = old);
    final key = GlobalKey<NavigatorState>();
    late bool active;
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: key,
        builder: (context, child) => WhaleMotionHost(child: child!),
        home: Builder(
          builder: (context) {
            active = WhaleMotion.enabled(context);
            return const Scaffold(body: Text('motion'));
          },
        ),
      ),
    );
    expect(active, isTrue);
    key.currentState!.push(
      MaterialPageRoute<void>(builder: (_) => const Scaffold()),
    );
    await tester.pumpAndSettle();
    expect(active, isFalse);
    key.currentState!.pop();
    await tester.pumpAndSettle();
    expect(active, isTrue);
    // Android notifies inactive before disabling frame delivery in paused.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(active, isFalse);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    expect(tester.binding.framesEnabled, isFalse);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(active, isTrue);
    WhaleMotion.preference.value = false;
    await tester.pump();
    expect(active, isFalse);
    expect(
      WhaleMotion.duration(tester.element(find.text('motion'))),
      Duration.zero,
    );
  });
}
