import 'core/presentation/whale_motion.dart';
import 'widgets/calendar_reminder_host.dart';
import 'core/database/app_database.dart';
import 'core/desire/daily_wake_store.dart';
import 'dart:async';

import 'features/singing/singing_backdrop.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

import 'core/platform/android_bridge.dart';
import 'core/presentation/app_theme.dart';
import 'core/presentation/chat_route_observer.dart';
import 'features/chat/chat_page.dart';
import 'features/chat/chat_appearance_settings.dart';
import 'features/home/companion_home_page.dart';
import 'features/inner/inner_page.dart';
import 'features/more/companion_more_page.dart';
import 'features/more/companion_domains_page.dart';
import 'features/settings/settings_page.dart';
import 'features/system/memory_benchmark_page.dart';
import 'features/system/system_page.dart';
import 'features/system/preflight_diagnostics_page.dart';
import 'features/system/real_device_checkpoint_page.dart';
import 'features/transfer/transfer_page.dart';
import 'features/valley/valley_link_page.dart';
import 'features/valley/valley_settings_launch.dart';
import 'widgets/companion_bottom_navigation.dart';

class AiCompanionApp extends StatelessWidget {
  const AiCompanionApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'AI Companion',
      navigatorObservers: [chatRouteObserver],
      locale: const Locale('zh', 'CN'),
      supportedLocales: const [
        Locale('zh', 'CN'),
        Locale('en'),
      ],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      themeMode: ThemeMode.dark,
      darkTheme: CompanionAppTheme.dark(),
      onGenerateRoute: (settings) => settings.name == '/capabilities'
          ? SingingBackdropRoute(settings: settings, builder: (_) => const _SecondaryScaffold(
              title: '能力', child: CapabilitiesDomainPage()))
          : null,
      routes: {
        '/transfer': (_) => const _SecondaryScaffold(
              title: '备份与恢复',
              child: TransferPage(),
            ),
        '/system': (_) => const _SecondaryScaffold(
              title: '权限与系统状态',
              child: SystemPage(),
            ),
        '/preflight': (_) => const _SecondaryScaffold(
              title: '真机测试前自检',
              child: PreflightDiagnosticsPage(),
            ),
        '/checkpoint': (_) => const _SecondaryScaffold(
              title: '第一次综合真机验收',
              child: RealDeviceCheckpointPage(),
            ),
        '/settings': (_) => const _SecondaryScaffold(
              title: 'AI 与陪伴设置',
              child: SettingsPage(),
            ),
        '/companion': (_) => const _SecondaryScaffold(
              title: '她',
              child: CompanionDomainPage(),
            ),
        '/relationship': (_) => const _SecondaryScaffold(
              title: '你们',
              child: RelationshipDomainPage(),
            ),
        '/perception': (_) => const _SecondaryScaffold(
              title: '手机感知',
              child: PerceptionDomainPage(),
            ),
        '/data-advanced': (_) => const _SecondaryScaffold(
              title: '数据与高级',
              child: DataAdvancedDomainPage(),
            ),
        '/memory-benchmark': (_) => const _SecondaryScaffold(title: '记忆测试', child: MemoryBenchmarkPage()),
        '/inner': (_) => const _SecondaryScaffold(
              title: '内在状态诊断',
              child: InnerPage(),
            ),
      },
      builder: (context, child) => WhaleMotionHost(
        child: CalendarReminderHost(child: child ?? const SizedBox()),
      ),
      home: const AppShell(),
    );
  }
}

class AppShell extends StatefulWidget {
  const AppShell({super.key});

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> with WidgetsBindingObserver {
  void _updateBackdrop() { if (mounted) setState(() {}); }
  int index = 0;
  final _chatKey = GlobalKey<ChatPageState>();
  final _valleyLaunch = ValleySettingsLaunch((_) => const ValleyLinkPage());
  StreamSubscription<void>? _openChatSubscription;
  late final StreamSubscription<bool?> _restoredAppearance;

  @override
  void initState() {
    super.initState();
    singingBackdrop.addListener(_updateBackdrop);
    _restoredAppearance = ChatAppearanceSettings.listenForRestore(
      AppDatabase.instance,
      () => _chatKey.currentState?.refreshRestoredAppearance(),
    );
    WidgetsBinding.instance.addObserver(this);
    _openChatSubscription = AndroidBridge.instance.openChatLaunches.listen((_) {
      _openChat();
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _consumeOpenChatLaunch();
    });
  }

  Future<void> _consumeOpenChatLaunch() async {
    final requested = await AndroidBridge.instance.consumeOpenChatLaunch();
    if (!mounted) return;
    if (requested) {
      _openChat();
    } else {
      await _valleyLaunch.consume(context);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _consumeOpenChatLaunch();
      unawaited(_ensureDailyWake());
    }
  }

  Future<void> _ensureDailyWake() async {
    try { await DailyWakeStore.read(await AppDatabase.instance.database, DateTime.now()); }
    catch (_) { /* The next behavior/prompt read retries without a second draw. */ }
  }

  @override
  void dispose() {
    singingBackdrop.removeListener(_updateBackdrop);
    WidgetsBinding.instance.removeObserver(this);
    _openChatSubscription?.cancel();
    unawaited(_restoredAppearance.cancel());
    super.dispose();
  }

  void _openChat() {
    if (!mounted) return;
    // AppShell stays mounted underneath pushed pages such as “查手机”. Merely
    // changing the IndexedStack tab therefore leaves that route covering the
    // chat page. An overlay “打开” request is an explicit request to return to
    // the real chat destination, so unwind every secondary route first.
    Navigator.maybeOf(context, rootNavigator: true)?.popUntil(
      (route) => route.isFirst,
    );
    _chatKey.currentState?.closeComposerToolsIfOpen();
    _chatKey.currentState?.closeWorkPanel();
    if (index != 1) setState(() => index = 1);
  }

  void _openMore() {
    if (!mounted) return;
    Navigator.maybeOf(context, rootNavigator: true)?.popUntil(
      (route) => route.isFirst,
    );
    if (index != 2) setState(() => index = 2);
  }

  @override
  Widget build(BuildContext context) {
    final visibleIndex = singingBackdrop.value ? 1 : index;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) async {
        if (didPop) return;
        if (MediaQuery.viewInsetsOf(context).bottom > 0) {
          FocusManager.instance.primaryFocus?.unfocus();
          return;
        }
        if (index == 1 && (_chatKey.currentState?.closeComposerToolsIfOpen() ?? false)) return;
        if (index == 1 && (_chatKey.currentState?.closeWorkPanel() ?? false)) return;
        if (index != 1) {
          setState(() => index = 1);
          return;
        }
        await const MethodChannel('ai_companion/task_navigation')
            .invokeMethod<void>('background');
      },
      child: Scaffold(
      body: SafeArea(
        bottom: false,
        child: IndexedStack(
          index: visibleIndex,
          children: [
            TickerMode(
              enabled: visibleIndex == 0,
              child: CompanionHomePage(onOpenChat: _openChat),
            ),
            TickerMode(
              enabled: visibleIndex == 1,
              child: ChatPage(
                key: _chatKey,
                active: visibleIndex == 1,
                onOpenMore: _openMore,
                onSelectMainTab: (value) => setState(() => index = value),
              ),
            ),
            const CompanionMorePage(),
          ],
        ),
      ),
      bottomNavigationBar: CompanionBottomNavigation(
        selectedIndex: visibleIndex,
        onDestinationSelected: (value) => setState(() => index = value),
      ),
    ));
  }
}

class _SecondaryScaffold extends StatelessWidget {
  const _SecondaryScaffold({
    required this.title,
    required this.child,
  });

  final String title;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(title)),
      body: child,
    );
  }
}
