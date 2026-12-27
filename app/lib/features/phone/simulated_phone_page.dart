import '../../core/presentation/whale_motion.dart';
import '../../core/wishes/wish_store.dart';
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../../core/database/app_database.dart';
import '../../core/illustration/illustration_job.dart';
import '../illustration/illustration_result_view.dart';
import '../../core/phone/mood_chart_layout.dart';
import '../../core/phone/phone_history_store.dart';
import '../../core/phone/simulated_phone_repository.dart';
import '../../core/models/companion_album.dart';
import '../../core/platform/android_bridge.dart';
import '../../core/storage/companion_album_storage.dart';
import '../../core/storage/generated_image_library.dart';
import 'album_delete_dialog.dart';
import 'collection_cover.dart';

const bg = Color(0xFF15131E);
const text1 = Color(0xFFF0F0F5);
const text2 = Color(0xFFC4BED0);
const text3 = Color(0xFFA39BAF);
const purple = Color(0xFFD1B6FA);
const blue = Color(0xFF60A5FA);
const cyan = Color(0xFF22D3EE);
const green = Color(0xFF34D399);
const red = Color(0xFFF87171);
const orange = Color(0xFFFB923C);
const pink = Color(0xFFF472B6);
const yellow = Color(0xFFFBBF24);

class SimulatedPhonePage extends StatefulWidget {
  const SimulatedPhonePage({super.key});

  @override
  State<SimulatedPhonePage> createState() => _SimulatedPhonePageState();
}

class _SimulatedPhonePageState extends State<SimulatedPhonePage> {
  late final SimulatedPhoneRepository repository =
      SimulatedPhoneRepository(AppDatabase.instance);
  SimulatedPhoneSnapshot? snapshot;
  Timer? timer;
  Timer? unlockTimer;
  Timer? homeTimer;
  DateTime now = DateTime.now();
  bool locked = true;
  bool unlocking = false;
  bool homeVisible = false;
  bool loading = true;
  bool changingSwitch = false;
  String? error;

  @override
  void initState() {
    super.initState();
    unawaited(load());
    timer = Timer.periodic(const Duration(seconds: 20), (_) {
      if (mounted) setState(() => now = DateTime.now());
    });
  }

  @override
  void dispose() {
    timer?.cancel();
    unlockTimer?.cancel();
    homeTimer?.cancel();
    super.dispose();
  }

  Future<void> load({bool silent = false}) async {
    if (!silent && mounted) {
      setState(() {
        loading = snapshot == null;
        error = null;
      });
    }
    try {
      final next = await repository.load(includeAlbumItems: false);
      if (!mounted) return;
      setState(() {
        snapshot = next;
        loading = false;
        error = null;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        loading = false;
        error = '暂时没能读取这台手机里的内容。';
      });
    }
  }

  Future<void> setEnabled(bool value) async {
    if (changingSwitch) return;
    setState(() => changingSwitch = true);
    try {
      await repository.setEnabled(value);
      await load(silent: true);
    } finally {
      if (mounted) setState(() => changingSwitch = false);
    }
  }

  void unlock() {
    if (!locked || unlocking) return;
    setState(() => unlocking = true);
    unlockTimer?.cancel();
    homeTimer?.cancel();
    unlockTimer = Timer(const Duration(milliseconds: 700), () {
      if (!mounted) return;
      setState(() {
        locked = false;
        unlocking = false;
      });
      homeTimer = Timer(const Duration(milliseconds: 100), () {
        if (mounted) setState(() => homeVisible = true);
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: bg,
      body: Stack(
          fit: StackFit.expand,
          children: [
            const Wallpaper(),
            IgnorePointer(
              ignoring: !homeVisible,
              child: AnimatedOpacity(
                opacity: homeVisible ? 1 : 0,
                duration: const Duration(milliseconds: 350),
                curve: Curves.ease,
                child: SafeArea(
                  child: Column(
                    children: [
                      PhoneStatusBar(now: now),
                      Expanded(
                        child: loading && snapshot == null
                            ? const Center(
                                child: CircularProgressIndicator(color: purple),
                              )
                            : HomeScreen(
                                snapshot: snapshot,
                                error: error,
                                changingSwitch: changingSwitch,
                                onEnabledChanged: setEnabled,
                                onRefresh: load,
                              ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            IgnorePointer(
              ignoring: !locked || unlocking,
              child: AnimatedOpacity(
                opacity: locked ? 1 : 0,
                duration: const Duration(milliseconds: 400),
                curve: Curves.ease,
                child: AnimatedSlide(
                  offset: locked ? Offset.zero : const Offset(0, -0.01),
                  duration: const Duration(milliseconds: 400),
                  curve: Curves.ease,
                  child: LockScreen(
                    now: now,
                    snapshot: snapshot,
                    onUnlock: unlock,
                  ),
                ),
              ),
            ),
            IgnorePointer(
              child: UnlockSuccessOverlay(visible: unlocking),
            ),
          ],
      ),
    );
  }
}

class Wallpaper extends StatelessWidget {
  const Wallpaper({super.key});

  @override
  Widget build(BuildContext context) => const DecoratedBox(
        decoration: BoxDecoration(
          color: bg,
          gradient: RadialGradient(
            center: Alignment(-0.86, -0.82),
            radius: 1.3,
            colors: [Color(0xFF2A1060), Color(0x001F1545)],
          ),
        ),
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: RadialGradient(
              center: Alignment(0.88, 0.84),
              radius: 1.2,
              colors: [Color(0xFF0A2450), Color(0x000A1E50)],
            ),
          ),
        ),
      );
}

class PhoneStatusBar extends StatelessWidget {
  const PhoneStatusBar({required this.now, super.key});
  final DateTime now;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(21, 8, 19, 6),
        child: SizedBox(
          height: 28,
          child: Stack(
            alignment: Alignment.center,
            children: [
              Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  phoneTime(now),
                  style: const TextStyle(
                    color: text1,
                    fontWeight: FontWeight.w700,
                    fontSize: 15,
                  ),
                ),
              ),
              const Align(
                alignment: Alignment.centerRight,
                child: Text('📶  🛜  🔋', style: TextStyle(fontSize: 12)),
              ),
            ],
          ),
        ),
      );
}

class LockScreen extends StatelessWidget {
  const LockScreen({
    required this.now,
    required this.snapshot,
    required this.onUnlock,
    super.key,
  });

  final DateTime now;
  final SimulatedPhoneSnapshot? snapshot;
  final VoidCallback onUnlock;

  @override
  Widget build(BuildContext context) {
    final latest = snapshot?.notes.firstOrNull ?? snapshot?.moods.firstOrNull;
    final notice = latest?.body ?? '有些没说出口的小事，被她留在了手机里。';
    return Material(
      color: bg.withValues(alpha: 0.97),
      child: Stack(
        fit: StackFit.expand,
        children: [
          const Wallpaper(),
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(25, 48, 25, 28),
              child: Column(
                children: [
                  Text(
                    phoneTime(now),
                    style: const TextStyle(
                      color: text1,
                      fontSize: 76,
                      fontWeight: FontWeight.w200,
                      height: 1,
                      letterSpacing: -4,
                    ),
                  ),
                  const SizedBox(height: 9),
                  Text(
                    phoneDate(now),
                    style: TextStyle(
                      color: Colors.white.withValues(alpha: 0.62),
                      fontSize: 16,
                    ),
                  ),
                  const Spacer(),
                  Glass(
                    radius: 18,
                    padding: const EdgeInsets.fromLTRB(15, 13, 15, 14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          '🐋  Whale Phone · 刚刚',
                          style: TextStyle(color: text2, fontSize: 11),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          notice,
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: text1,
                            fontSize: 14,
                            height: 1.45,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const Spacer(),
                  const Text(
                    '上滑解锁',
                    style: TextStyle(color: text3, fontSize: 12),
                  ),
                  const SizedBox(height: 13),
                  ReferenceUnlockControl(onUnlock: onUnlock),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class ReferenceUnlockControl extends StatefulWidget {
  const ReferenceUnlockControl({required this.onUnlock, super.key});

  final VoidCallback onUnlock;

  @override
  State<ReferenceUnlockControl> createState() =>
      _ReferenceUnlockControlState();
}

class _ReferenceUnlockControlState extends State<ReferenceUnlockControl>
    with TickerProviderStateMixin {
  static const double slideDistance = 100;
  static const Curve reboundCurve = Cubic(0.4, 0, 0.2, 1);

  late final AnimationController pulseController = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 2500),
  );
  late final AnimationController reboundController = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 300),
  )..addListener(_tickRebound);

  double drag = 0;
  double reboundStart = 0;
  double dragOriginY = 0;
  double dragAtPress = 0;
  bool pressed = false;
  bool dragging = false;

  bool _allowPulse = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _allowPulse = WhaleMotion.enabled(context);
    _syncPulse();
  }

  void _syncPulse() {
    if (!pressed && !dragging && _allowPulse) {
      if (!pulseController.isAnimating) pulseController.repeat();
    } else {
      pulseController.stop();
    }
  }

  void _tickRebound() {
    if (!mounted) return;
    final eased = reboundCurve.transform(reboundController.value);
    setState(() => drag = reboundStart * (1 - eased));
  }

  void _press(DragDownDetails details) {
    reboundController.stop();
    pulseController.stop();
    setState(() {
      pressed = true;
      dragOriginY = details.globalPosition.dy;
      dragAtPress = drag;
    });
  }

  void _startDrag(DragStartDetails _) {
    setState(() => dragging = true);
  }

  void _updateDrag(DragUpdateDetails details) {
    if (!dragging) return;
    setState(() {
      drag = (dragAtPress + dragOriginY - details.globalPosition.dy)
          .clamp(0, slideDistance)
          .toDouble();
    });
  }

  void _finishDrag({bool cancelled = false}) {
    if (!dragging) {
      _releasePress();
      return;
    }
    final completed = !cancelled && drag >= slideDistance;
    setState(() {
      pressed = false;
      dragging = false;
    });
    pulseController.reset();
    _syncPulse();
    reboundStart = drag;
    reboundController.forward(from: 0);
    if (completed) widget.onUnlock();
  }

  void _releasePress() {
    if (!pressed) return;
    setState(() => pressed = false);
    pulseController.reset();
    _syncPulse();
  }

  @override
  void dispose() {
    pulseController.dispose();
    reboundController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => SizedBox(
        width: 56,
        height: 156,
        child: Stack(
          alignment: Alignment.bottomCenter,
          children: [
            Positioned(
              top: 0,
              child: Container(
                width: 1,
                height: 100,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(1),
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      Colors.white.withValues(alpha: 0),
                      Colors.white.withValues(alpha: 0.18),
                    ],
                  ),
                ),
              ),
            ),
            Transform.translate(
              offset: Offset(0, -drag),
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onVerticalDragDown: _press,
                onVerticalDragStart: _startDrag,
                onVerticalDragUpdate: _updateDrag,
                onVerticalDragEnd: (_) => _finishDrag(),
                onVerticalDragCancel: () => _finishDrag(cancelled: true),
                child: AnimatedBuilder(
                  animation: pulseController,
                  builder: (context, child) {
                    final active = pressed || dragging;
                    final expansion = active
                        ? 0.0
                        : math.sin(math.pi * pulseController.value);
                    return Container(
                      width: 56,
                      height: 56,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        boxShadow: active
                            ? const []
                            : [
                                BoxShadow(
                                  color: purple.withValues(
                                    alpha: 0.15 * (1 - expansion),
                                  ),
                                  spreadRadius: 10 * expansion,
                                ),
                              ],
                      ),
                      child: ClipOval(
                        child: BackdropFilter(
                          filter: ui.ImageFilter.blur(sigmaX: 10, sigmaY: 10),
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 200),
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: Colors.white.withValues(
                                alpha: active ? 0.18 : 0.08,
                              ),
                              border: Border.all(
                                color: Colors.white.withValues(alpha: 0.18),
                              ),
                            ),
                            child: child,
                          ),
                        ),
                      ),
                    );
                  },
                  child: Center(
                    child: Text(
                      '↑',
                      style: TextStyle(
                        color: Colors.white.withValues(alpha: 0.70),
                        fontSize: 22,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      );
}

class UnlockSuccessOverlay extends StatelessWidget {
  const UnlockSuccessOverlay({required this.visible, super.key});

  final bool visible;

  @override
  Widget build(BuildContext context) => AnimatedOpacity(
        opacity: visible ? 1 : 0,
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeOut,
        child: ColoredBox(
          color: Colors.black.withValues(alpha: 0.60),
          child: Center(
            child: AnimatedScale(
              scale: visible ? 1 : 0.60,
              duration: const Duration(milliseconds: 450),
              curve: Curves.easeOutCubic,
              child: Container(
                width: 108,
                height: 108,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(color: purple, width: 2.5),
                  boxShadow: [
                    BoxShadow(
                      color: purple.withValues(alpha: 0.40),
                      blurRadius: 26,
                    ),
                  ],
                ),
                child: const Text('✅', style: TextStyle(fontSize: 42)),
              ),
            ),
          ),
        ),
      );
}

class HomeScreen extends StatelessWidget {
  const HomeScreen({
    required this.snapshot,
    required this.error,
    required this.changingSwitch,
    required this.onEnabledChanged,
    required this.onRefresh,
    super.key,
  });

  final SimulatedPhoneSnapshot? snapshot;
  final String? error;
  final bool changingSwitch;
  final ValueChanged<bool> onEnabledChanged;
  final Future<void> Function({bool silent}) onRefresh;

  @override
  Widget build(BuildContext context) {
    final apps = buildApps(snapshot, onRefresh);
    return Column(
      children: [
        Expanded(
          child: RefreshIndicator(
            onRefresh: () => onRefresh(),
            color: purple,
            backgroundColor: const Color(0xFF151625),
            child: ListView(
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.fromLTRB(14, 4, 14, 12),
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Expanded(
                      child: Glass(
                        radius: 28,
                        padding: const EdgeInsets.fromLTRB(7, 6, 8, 6),
                        child: Row(
                          children: [
                            const CircleAvatar(
                              radius: 18,
                              backgroundColor: Color(0xFFEEEAF8),
                              backgroundImage: AssetImage(
                                'assets/appearance/chat_avatar.webp',
                              ),
                            ),
                            const SizedBox(width: 9),
                            Expanded(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  const Text(
                                    'Whale Phone',
                                    maxLines: 1,
                                    softWrap: false,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      color: text1,
                                      fontSize: 14,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                  Text(
                                    snapshot?.enabled == false
                                        ? '更新已暂停'
                                        : '生活更新中',
                                    maxLines: 1,
                                    softWrap: false,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: text3,
                                      fontSize: 10.5,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            if (changingSwitch)
                              const SizedBox.square(
                                dimension: 21,
                                child: CircularProgressIndicator(strokeWidth: 2),
                              )
                            else
                              SizedBox(
                                width: 45,
                                height: 30,
                                child: FittedBox(
                                  fit: BoxFit.contain,
                                  child: Switch(
                                    value: snapshot?.enabled ?? true,
                                    activeThumbColor: purple,
                                    onChanged: onEnabledChanged,
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    IconButton.filledTonal(
                      onPressed: () => Navigator.of(context).pop(),
                      style: IconButton.styleFrom(
                        backgroundColor: Colors.white.withValues(alpha: 0.07),
                        foregroundColor: text2,
                      ),
                      icon: const Icon(Icons.close_rounded, size: 19),
                    ),
                  ],
                ),
                if (error != null) ...[
                  const SizedBox(height: 8),
                  Text(error!, style: const TextStyle(color: Color(0xFFFF9DA8))),
                ],
                // Move only the first row down and keep the second row almost
                // where it was: the matching spacing reduction closes the
                // oversized inter-row gap seen on the real device.
                const SizedBox(height: 34),
                GridView.builder(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  gridDelegate:
                      const SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: 4,
                    mainAxisSpacing: 10,
                    crossAxisSpacing: 4,
                    childAspectRatio: 0.78,
                  ),
                  itemCount: apps.length,
                  itemBuilder: (_, index) => AppIcon(item: apps[index]),
                ),
              ],
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 4, 14, 0),
          child: Glass(
            radius: 24,
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceAround,
              children: [apps[0], apps[1], apps[7]]
                  .map((item) => DockIcon(item: item))
                  .toList(),
            ),
          ),
        ),
        const SizedBox(height: 8),
        const Text(
          '关闭更新不会删除历史 · 塔罗牌仍会每天更新',
          textAlign: TextAlign.center,
          style: TextStyle(color: text3, fontSize: 11),
        ),
        const SizedBox(height: 8),
        const HomeIndicator(),
        const SizedBox(height: 3),
      ],
    );
  }
}

class PhoneAppItem {
  const PhoneAppItem({
    required this.title,
    required this.emoji,
    required this.colors,
    required this.page,
    this.badge,
    this.onOpen,
    this.onClosed,
  });

  final String title;
  final String emoji;
  final List<Color> colors;
  final int? badge;
  final Widget page;
  final Future<void> Function()? onOpen;
  final Future<void> Function()? onClosed;
}

List<PhoneAppItem> buildApps(
  SimulatedPhoneSnapshot? snapshot,
  Future<void> Function({bool silent}) onRefresh,
) {
  final repository = SimulatedPhoneRepository(AppDatabase.instance);
  Future<void> refreshAfterClose() => onRefresh(silent: true);
  return [
    PhoneAppItem(
      title: '相册',
      emoji: '🖼️',
      colors: const [Color(0xFF381146), Color(0xFF8B5CF6)],
      badge: snapshot?.albumUnread,
      onClosed: refreshAfterClose,
      page: AlbumPage(
        repository: repository,
      ),
    ),
    PhoneAppItem(
      title: '浏览器',
      emoji: '🌐',
      colors: const [Color(0xFF062D5D), Color(0xFF3B82F6)],
      onClosed: refreshAfterClose,
      page: BrowserPage(
        entries: snapshot?.browserVisits ?? const [],
        repository: repository,
      ),
    ),
    PhoneAppItem(
      title: '随笔',
      emoji: '📝',
      colors: const [Color(0xFF493D04), yellow],
      badge: snapshot?.notesUnread,
      onOpen: repository.markNotesRead,
      onClosed: refreshAfterClose,
      page: NotesPage(db: repository.db, entries: (snapshot?.notes ?? const <SimulatedPhoneEntry>[]).take(50).toList()),
    ),
    PhoneAppItem(
      title: '心情',
      emoji: '💗',
      colors: const [Color(0xFF50101A), pink],
      page: MoodPage(entries: snapshot?.moods ?? const []),
    ),
    PhoneAppItem(
      title: '愿望单',
      emoji: '✨',
      colors: const [Color(0xFF261153), purple],
      badge: snapshot?.wishesUnread,
      onOpen: repository.markWishesRead,
      onClosed: refreshAfterClose,
      page: WishPage(snapshot: snapshot),
    ),
    PhoneAppItem(
      title: '日记',
      emoji: '📔',
      colors: const [Color(0xFF0A3526), green],
      badge: snapshot?.diaryUnread,
      onOpen: repository.markDiaryRead,
      onClosed: refreshAfterClose,
      page: DiaryPage(entries: snapshot?.diary ?? const [], db: repository.db),
    ),
    PhoneAppItem(
      title: '日历',
      emoji: '📅',
      colors: const [Color(0xFF143342), cyan],
      page: PhoneCalendarPage(db: repository.db),
    ),
    PhoneAppItem(
      title: '塔罗牌',
      emoji: '🔮',
      colors: const [Color(0xFF301044), Color(0xFFE879F9)],
      page: TarotPage(
        self: snapshot?.tarotSelf,
        user: snapshot?.tarotUser,
      ),
    ),
  ]..sort((a, b) {
    const order = ['相册', '浏览器', '心情', '塔罗牌', '愿望单', '日记', '随笔', '日历'];
    return order.indexOf(a.title).compareTo(order.indexOf(b.title));
  });
}

Future<void> openPhoneApp(BuildContext context, PhoneAppItem item) async {
  final onOpen = item.onOpen;
  if (onOpen != null) await onOpen();
  if (!context.mounted) return;
  await openPhonePage(context, item.page);
  final onClosed = item.onClosed;
  if (onClosed != null) await onClosed();
}

class AppIcon extends StatelessWidget {
  const AppIcon({required this.item, super.key});
  final PhoneAppItem item;

  @override
  Widget build(BuildContext context) => InkResponse(
        onTap: () => openPhoneApp(context, item),
        radius: 42,
        child: Column(
          children: [
            Stack(
              clipBehavior: Clip.none,
              children: [
                Container(
                  width: 59,
                  height: 59,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: item.colors,
                    ),
                    borderRadius: BorderRadius.circular(15),
                    border: Border.all(
                      color: Colors.white.withValues(alpha: 0.13),
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: item.colors.last.withValues(alpha: 0.18),
                        blurRadius: 16,
                        offset: const Offset(0, 7),
                      ),
                    ],
                  ),
                  child: Text(item.emoji,
                      style: const TextStyle(fontSize: 27)),
                ),
                if ((item.badge ?? 0) > 0)
                  Positioned(
                    right: -5,
                    top: -5,
                    child: Container(
                      constraints:
                          const BoxConstraints(minWidth: 18, minHeight: 18),
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: red,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: bg, width: 1.5),
                      ),
                      child: Text(
                        item.badge.toString(),
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 9,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 7),
            Text(
              item.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: text1, fontSize: 11.5),
            ),
          ],
        ),
      );
}

class DockIcon extends StatelessWidget {
  const DockIcon({required this.item, super.key});
  final PhoneAppItem item;

  @override
  Widget build(BuildContext context) => InkResponse(
        onTap: () => openPhoneApp(context, item),
        radius: 32,
        child: Container(
          width: 52,
          height: 52,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            gradient: LinearGradient(colors: item.colors),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: Colors.white.withValues(alpha: 0.12)),
          ),
          child: Text(item.emoji, style: const TextStyle(fontSize: 23)),
        ),
      );
}

class AlbumPage extends StatefulWidget {
  const AlbumPage({required this.repository, super.key});
  final SimulatedPhoneRepository repository;

  @override
  State<AlbumPage> createState() => _AlbumPageState();
}

class _AlbumPageState extends State<AlbumPage> {
  String category = 'all';
  final entries = <CompanionAlbumItem>[];
  final scroll = ScrollController();
  final seen = <String>{};
  final pending = <String, CompanionAlbumItem>{};
  int total = 0;
  int generation = 0;
  bool loading = true;
  bool hasMore = false;
  bool failed = false;

  @override
  void initState() {
    super.initState();
    scroll.addListener(_nearEnd);
    unawaited(_load());
  }

  @override
  void dispose() {
    scroll.dispose();
    super.dispose();
  }

  void _nearEnd() {
    if (hasMore && !failed && !loading && scroll.position.extentAfter < 240) {
      setState(() => loading = true);
      unawaited(_load());
    }
  }

  void _select(String next) {
    if (next == category) return;
    generation++;
    if (scroll.hasClients) scroll.jumpTo(0);
    setState(() {
      entries.clear();
      total = 0;
      category = next;
      loading = true;
      failed = false;
      hasMore = false;
    });
    unawaited(_load());
  }

  Future<void> _load() async {
    final request = ++generation;
    try {
      final page = await widget.repository.db.phoneAlbumPage(
        category: category,
        before: entries.lastOrNull,
      );
      if (!mounted || request != generation) return;
      setState(() {
        entries.addAll(page.items);
        total = page.total;
        hasMore = page.hasMore;
        failed = false;
        loading = false;
      });
    } catch (_) {
      if (!mounted || request != generation) return;
      setState(() {
        failed = true;
        loading = false;
      });
    }
  }

  // The sliver grid has zero cache extent. Only children built for this
  // viewport are acknowledged, never all rows in the query or even the page.
  void _displayed(CompanionAlbumItem item) {
    if (!item.unread || !seen.add(item.id)) return;
    if (pending.isEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!mounted) return;
        final batch = pending.values.toList();
        pending.clear();
        try {
          await widget.repository.markAlbumRead(batch);
        } catch (_) {
          // Badge updates can be retried when the thumbnails are shown again.
          seen.removeAll(batch.map((item) => item.id));
        }
      });
    }
    pending[item.id] = item;
  }

  Future<void> _open(CompanionAlbumItem item) async {
    await openPhonePage(
      context,
      AlbumDetailPage(item: item, repository: widget.repository),
    );
    if (!mounted) return;
    // A tag change or deletion may take this item out of the current filter.
    // Recheck that one row, keeping the scroll position and all earlier pages.
    final request = generation;
    try {
      final result = await widget.repository.db.phoneAlbumPage(
        category: category, onlyId: item.id,
      );
      if (!mounted || request != generation) return;
      final index = entries.indexWhere((e) => e.id == item.id);
      if (index < 0) return;
      setState(() {
        if (result.items.isEmpty) {
          entries.removeAt(index);
        } else {
          entries[index] = result.items.single;
        }
        total = result.total;
      });
    } catch (_) {
      if (mounted && request == generation) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('未能刷新图片信息，请重新打开相册。')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) => PhoneAppScaffold(
    emoji: '🖼️',
    title: '相册',
    actions: [
      IconButton(
        tooltip: '清理未引用缓存',
        onPressed: () async {
          final removed = await widget.repository.clearAlbumCache();
          if (!context.mounted) return;
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('已清理 $removed 个未引用图片文件')),
          );
        },
        icon: const Icon(Icons.cleaning_services_outlined, size: 20),
      ),
    ],
    child: Column(children: [
      SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
        child: Row(children: [
          _AlbumFilter(
            label: '全部',
            active: category == 'all',
            onTap: () => _select('all'),
          ),
          for (final value in companionAlbumTagKeys)
            _AlbumFilter(
              label: albumCategoryLabel(value),
              active: category == value,
              onTap: () => _select(value),
            ),
        ]),
      ),
      Expanded(
        child: CustomScrollView(
          controller: scroll,
          cacheExtent: 0,
          slivers: [
            if (total > 0)
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 6, 12, 13),
                  child: CollectionCover(
                    art: CollectionArt.album,
                    title: '$total 张',
                    detail: '原图仅存本机',
                  ),
                ),
              ),
            if (entries.isEmpty && !loading && !failed && !hasMore)
              SliverFillRemaining(
                hasScrollBody: false,
                child: category == 'all'
                    ? const HonestEmpty(
                        emoji: '🌊',
                        title: '还没有保存图片',
                        body: '只有她真正看过并决定收藏的图片才会出现在这里。',
                      )
                    : const HonestEmpty(
                        emoji: '🫧',
                        title: '这个分类还是空的',
                        body: '她还没有把图片放进这里。',
                      ),
              ),
            SliverPadding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              sliver: SliverGrid.builder(
                itemCount: entries.length,
                gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: 3,
                  mainAxisSpacing: 6,
                  crossAxisSpacing: 6,
                ),
                itemBuilder: (context, index) {
                  final item = entries[index];
                  _displayed(item);
                  return _AlbumTile(
                    key: ValueKey((item.id, item.thumbnailPath)),
                    storage: widget.repository.albumStorage,
                    item: item,
                    onTap: () => _open(item),
                  );
                },
              ),
            ),
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 16),
                child: Center(
                  child: loading
                      ? const CircularProgressIndicator()
                      : failed || hasMore
                          ? TextButton(
                              onPressed: () {
                                setState(() => loading = true);
                                unawaited(_load());
                              },
                              child: Text(failed ? '加载失败，点此重试' : '加载更多'),
                            )
                          : const SizedBox.shrink(),
                ),
              ),
            ),
          ],
        ),
      ),
    ]),
  );
}

class _AlbumFilter extends StatelessWidget {
  const _AlbumFilter({
    required this.label,
    required this.active,
    required this.onTap,
  });
  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(right: 7),
        child: ChoiceChip(
          label: Text(label),
          selected: active,
          onSelected: (_) => onTap(),
          selectedColor: purple.withValues(alpha: 0.19),
          backgroundColor: Colors.white.withValues(alpha: 0.055),
          side: BorderSide(
            color: active
                ? purple.withValues(alpha: 0.36)
                : Colors.white.withValues(alpha: 0.08),
          ),
          labelStyle: TextStyle(color: active ? text1 : text2),
          showCheckmark: false,
        ),
      );
}

class _AlbumTile extends StatelessWidget {
  const _AlbumTile({
    required this.item,
    required this.onTap,
    required this.storage,
    super.key,
  });
  final CompanionAlbumStorage storage;
  final CompanionAlbumItem item;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: Stack(
            fit: StackFit.expand,
            children: [
              _AlbumPreview(storage: storage, thumbnail: item.thumbnailPath),
              if (item.isPendingDelete)
                Positioned(
                  left: 5,
                  right: 5,
                  bottom: 5,
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 5, vertical: 3),
                    decoration: BoxDecoration(
                      color: const Color(0xDDB91C1C),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: const Text(
                      '1小时后清理',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: Colors.white, fontSize: 9),
                    ),
                  ),
                ),
            ],
          ),
        ),
      );
}

/// Thumbnail decoding is shared by the grid and the detail card. Only the
/// latter may fall back to a size-limited original if the preview is missing.
class _AlbumPreview extends StatefulWidget {
  const _AlbumPreview({
    required this.storage,
    required this.thumbnail,
    this.original,
    this.detail = false,
    super.key,
  });
  final CompanionAlbumStorage storage;
  final String thumbnail;
  final String? original;
  final bool detail;

  @override
  State<_AlbumPreview> createState() => _AlbumPreviewState();
}

class _AlbumPreviewState extends State<_AlbumPreview> {
  late final thumbnail = _resolve(widget.thumbnail);
  late final fallback = _resolve(widget.original);

  Future<File?> _resolve(String? path) async {
    if (path == null || path.isEmpty) return null;
    try {
      final file = await widget.storage.fileFor(path);
      return await file.exists() ? file : null;
    } catch (_) {
      return null;
    }
  }

  Widget _image(int pixels, {bool original = false}) {
    Widget onFailure() => !original && widget.original != null
        ? _image(pixels, original: true)
        : const _MissingAlbumImage();
    return FutureBuilder<File?>(
      future: original ? fallback : thumbnail,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const ColoredBox(color: Color(0x191F2937));
        }
        final file = snapshot.data;
        if (file == null) return onFailure();
        return Image(
          image: ResizeImage(
            FileImage(file),
            width: pixels,
            height: pixels,
            policy: ResizeImagePolicy.fit,
          ),
          fit: widget.detail ? BoxFit.contain : BoxFit.cover,
          errorBuilder: (_, __, ___) => onFailure(),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final edge = constraints.biggest.longestSide;
      final pixels = (edge * MediaQuery.devicePixelRatioOf(context))
          .ceil().clamp(1, 1024).toInt();
      return _image(pixels);
    },
  );
}

class _MissingAlbumImage extends StatelessWidget {
  const _MissingAlbumImage();

  @override
  Widget build(BuildContext context) => Container(
        color: Colors.white.withValues(alpha: 0.04),
        alignment: Alignment.center,
        child: const Text('🫥', style: TextStyle(fontSize: 26)),
      );
}

class AlbumDetailPage extends StatefulWidget {
  const AlbumDetailPage({
    required this.item,
    required this.repository,
    super.key,
  });
  final CompanionAlbumItem item;
  final SimulatedPhoneRepository repository;

  @override
  State<AlbumDetailPage> createState() => _AlbumDetailPageState();
}

class _AlbumDetailPageState extends State<AlbumDetailPage> {
  late String feedback = widget.item.feedback;
  late String comment = widget.item.comment;
  late Set<String> tags = widget.item.tags.toSet();
  bool busy = false;

  Future<void> toggleTag(String value) async {
    if (busy || !companionAlbumTagKeys.contains(value)) return;
    final next = tags.toSet();
    if (value == 'other') {
      if (!next.contains('other')) {
        next
          ..clear()
          ..add('other');
      }
    } else if (!next.add(value)) {
      next.remove(value);
    }
    next.remove('other');
    if (next.isEmpty) next.add('other');
    if (next.length == tags.length && next.containsAll(tags)) return;
    setState(() => busy = true);
    try {
      await widget.repository.setAlbumTags(widget.item.id, next);
      if (mounted) setState(() => tags = next);
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<File?> _bestImageFile() async {
    final path = widget.item.hasOriginal
        ? widget.item.originalPath
        : widget.item.thumbnailPath;
    if (path.isEmpty) return null;
    try {
      final file = await widget.repository.albumStorage.fileFor(path);
      return await file.exists() ? file : null;
    } catch (_) {
      return null;
    }
  }

  Future<void> openImageViewer() async {
    final file = await _bestImageFile();
    if (!mounted) return;
    if (file == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('本地图片文件已经不存在')),
      );
      return;
    }
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (context) => Scaffold(
          backgroundColor: Colors.black,
          appBar: AppBar(
            backgroundColor: Colors.black,
            foregroundColor: Colors.white,
            title: Text(
              widget.item.title.isEmpty ? '查看图片' : widget.item.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            actions: [
              if (widget.item.hasOriginal)
                IconButton(
                  tooltip: '保存到手机相册',
                  onPressed: saveOriginalToGallery,
                  icon: const Icon(Icons.download_outlined),
                ),
            ],
          ),
          body: InteractiveViewer(
            minScale: 0.8,
            maxScale: 8,
            boundaryMargin: const EdgeInsets.all(96),
            clipBehavior: Clip.none,
            child: Center(child: Image.file(file, fit: BoxFit.contain)),
          ),
        ),
      ),
    );
  }

  Future<void> saveOriginalToGallery() async {
    if (!widget.item.hasOriginal) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('这张旧图没有可导出的原图文件')),
      );
      return;
    }
    final file = await _bestImageFile();
    if (!mounted) return;
    if (file == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('原图文件已经不存在')),
      );
      return;
    }
    final selected = widget.item;
    final saved = await AndroidBridge.instance.saveImageToGallery(
      sourcePath: file.path,
      suggestedName:
          widget.item.title.isEmpty ? 'AI_Companion_Image' : widget.item.title,
      mimeType: widget.item.originalMimeType,
      stillCurrent: () async => mounted && identical(widget.item, selected),
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          saved ? '已保存到手机相册的 AI Companion 文件夹' : '保存失败，请检查相册权限和存储空间',
        ),
      ),
    );
  }

  Future<void> openSource() async {
    final opened = await AndroidBridge.instance.openExternalHttpsUrl(
      widget.item.sourceUrl,
    );
    if (!mounted || opened) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('没有可打开的安全 HTTPS 图片来源')),
    );
  }

  Future<void> setFeedback(String value) async {
    if (busy) return;
    setState(() => busy = true);
    try {
      await widget.repository.setAlbumFeedback(
        widget.item.id,
        feedback: value,
        comment: comment,
      );
      if (!mounted) return;
      setState(() => feedback = value);
      if (value == 'dislike') {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('已记录审美偏好；这张图会在 1 小时后清理')),
        );
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> editComment() async {
    final controller = TextEditingController(text: comment);
    final value = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('给这张图留个备注'),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLength: 600,
          maxLines: 4,
          decoration: const InputDecoration(hintText: '不会变成聊天消息或事实记忆'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text.trim()),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (value == null) return;
    await widget.repository.setAlbumFeedback(
      widget.item.id,
      feedback: feedback,
      comment: value,
    );
    if (mounted) setState(() => comment = value);
  }

  Future<void> deleteNow() async {
    if (busy) return;
    setState(() => busy = true);
    final item = widget.item;
    final repository = widget.repository;
    final library = GeneratedImageLibrary(repository.db);
    try {
      var managedCopy = false;
      final collected = item.lifecycle == CompanionAlbumItem.saved &&
          !item.nsfw &&
          companionAlbumLibrarySources.contains(item.sourceKind);
      final copyId = collected && item.blobId.isEmpty
          ? item.originalContentSha256
          : item.blobId;
      if ((item.sourceKind == 'generated_illustration' || collected) && copyId.isNotEmpty) {
        try {
          managedCopy = await library.hasCopy(copyId);
        } catch (_) {
          // An unavailable library cannot block removal of an album entry.
        }
      }
      if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
      final choice = await showDialog<AlbumDeleteChoice>(
        context: context,
        builder: (_) => AlbumDeleteDialog(managedCopy: managedCopy),
      );
      if (choice == null || !mounted) return;
      await repository.deleteAlbumItem(item.id);
      String? note;
      if (managedCopy && choice == AlbumDeleteChoice.albumAndLibrary) {
        try {
          note = await library.deleteIfUnreferenced(copyId);
        } catch (_) {
          note = '已删除收藏，图片库副本的删除结果未能确认。';
        }
      }
      if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
      if (note != null && note.isNotEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(note)));
      }
      Navigator.pop(context);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('未能完成删除，请刷新相册后核对。')),
        );
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => PhoneAppScaffold(
        emoji: '🖼️',
        title: widget.item.title.isEmpty ? '图片详情' : widget.item.title,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(14, 14, 14, 30),
          children: [
            GestureDetector(
              onTap: openImageViewer,
              onLongPress:
                  widget.item.hasOriginal ? saveOriginalToGallery : null,
              child: AspectRatio(
                aspectRatio: 1,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(18),
                  child: _AlbumPreview(
                    key: ValueKey((widget.item.id, widget.item.thumbnailPath, widget.item.originalPath)),
                    storage: widget.repository.albumStorage,
                    thumbnail: widget.item.thumbnailPath,
                    original: widget.item.hasOriginal ? widget.item.originalPath : null,
                    detail: true,
                  ),
                ),
              ),
            ),
            const SizedBox(height: 7),
            Text(
              widget.item.hasOriginal
                  ? '点击查看原图并缩放 · 长按保存到手机相册'
                  : '点击可查看现有预览图 · 当前没有可导出的原图',
              textAlign: TextAlign.center,
              style: const TextStyle(color: text3, fontSize: 11),
            ),
            const SizedBox(height: 15),
            Text(
              widget.item.summary,
              style: const TextStyle(color: text1, height: 1.55),
            ),
            if (widget.item.reason.isNotEmpty) ...[
              const SizedBox(height: 9),
              Text(
                '她保存它的理由：${widget.item.reason}',
                style: const TextStyle(color: purple, height: 1.5),
              ),
            ],
            const SizedBox(height: 12),
            Text(
              '来源：${widget.item.sourceDomain.isEmpty ? '你发来的图片' : widget.item.sourceDomain}'
              ' · ${tags.map(albumCategoryLabel).join('、')}',
              style: const TextStyle(color: text3, fontSize: 11),
            ),
            const SizedBox(height: 5),
            Text(
              '保存时间：${phoneDateTime(widget.item.savedAt ?? widget.item.createdAt)}',
              style: const TextStyle(color: text3, fontSize: 11),
            ),
            if (widget.item.sourceUrl.startsWith('https://')) ...[
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  onPressed: busy ? null : openSource,
                  icon: const Icon(Icons.open_in_new, size: 16),
                  label: const Text('打开图片来源'),
                ),
              ),
            ],
            const SizedBox(height: 12),
            const Text(
              '标签（可多选）',
              style: TextStyle(color: text2, fontSize: 12),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: companionAlbumTagKeys
                  .map(
                    (value) => FilterChip(
                      label: Text(albumCategoryLabel(value)),
                      selected: tags.contains(value),
                      onSelected: busy ? null : (_) => toggleTag(value),
                      selectedColor: purple.withValues(alpha: 0.28),
                    ),
                  )
                  .toList(),
            ),
            if (widget.item.hasOriginal) ...[
              const SizedBox(height: 12),
              Align(
                alignment: Alignment.centerLeft,
                child: OutlinedButton.icon(
                  onPressed: busy ? null : saveOriginalToGallery,
                  icon: const Icon(Icons.download_outlined, size: 17),
                  label: const Text('保存原图到手机相册'),
                ),
              ),
            ],
            const SizedBox(height: 18),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                _FeedbackButton(
                  label: '👍 喜欢',
                  active: feedback == 'like',
                  onPressed: busy ? null : () => setFeedback('like'),
                ),
                _FeedbackButton(
                  label: '👎 不喜欢',
                  active: feedback == 'dislike',
                  onPressed: busy ? null : () => setFeedback('dislike'),
                ),
                _FeedbackButton(
                  label: '➖ 不判断',
                  active: feedback == 'neutral',
                  onPressed: busy ? null : () => setFeedback('neutral'),
                ),
                OutlinedButton.icon(
                  onPressed: busy ? null : editComment,
                  icon: const Icon(Icons.mode_comment_outlined, size: 16),
                  label: Text(comment.isEmpty ? '留言' : '修改留言'),
                ),
                OutlinedButton.icon(
                  onPressed: busy ? null : deleteNow,
                  icon: const Icon(Icons.delete_outline, size: 16),
                  label: const Text('删除'),
                ),
              ],
            ),
            if (comment.isNotEmpty) ...[
              const SizedBox(height: 14),
              Container(
                padding: const EdgeInsets.all(13),
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.055),
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Text(comment,
                    style: const TextStyle(color: text2, height: 1.5)),
              ),
            ],
          ],
        ),
      );
}

class _FeedbackButton extends StatelessWidget {
  const _FeedbackButton({
    required this.label,
    required this.active,
    required this.onPressed,
  });
  final String label;
  final bool active;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => FilledButton.tonal(
        onPressed: onPressed,
        style: FilledButton.styleFrom(
          backgroundColor:
              active ? purple.withValues(alpha: 0.32) : null,
        ),
        child: Text(label),
      );
}

class BrowserPage extends StatefulWidget {
  const BrowserPage({
    required this.entries,
    required this.repository,
    super.key,
  });
  final List<CompanionBrowserVisit> entries;
  final SimulatedPhoneRepository repository;

  @override
  State<BrowserPage> createState() => _BrowserPageState();
}

class _BrowserPageState extends State<BrowserPage> {
  late List<CompanionBrowserVisit> entries;

  @override
  void initState() {
    super.initState();
    entries = <CompanionBrowserVisit>[...widget.entries];
  }

  Future<void> deleteEntry(CompanionBrowserVisit entry) async {
    final confirmed = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('删除这条浏览记录？'),
            content: const Text(
              '这会同时停用它的分享候选和来源型知识；不会删除原网页。',
            ),
            actions: <Widget>[
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('删除'),
              ),
            ],
          ),
        ) ??
        false;
    if (!confirmed) return;
    final deleted = await widget.repository.deleteBrowserVisit(entry.id);
    if (!mounted) return;
    if (deleted) {
      setState(() => entries.removeWhere((item) => item.id == entry.id));
    }
  }

  @override
  Widget build(BuildContext context) => PhoneAppScaffold(
        emoji: '🌐',
        title: '浏览器',
        child: entries.isEmpty
            ? const HonestEmpty(
                emoji: '🧭',
                title: '没有真实浏览记录',
                body: '这里只显示她真正完成的自主公开网页搜索；失败、测试和搜索意图不会冒充历史。',
              )
            : ListView.separated(
                padding: const EdgeInsets.fromLTRB(14, 12, 14, 28),
                itemCount: entries.length,
                separatorBuilder: (_, __) => const SizedBox(height: 9),
                itemBuilder: (context, index) {
                  final entry = entries[index];
                  final radius = BorderRadius.circular(16);
                  return Material(
                    color: Colors.transparent,
                    borderRadius: radius,
                    clipBehavior: Clip.antiAlias,
                    child: Ink(
                      decoration: BoxDecoration(
                        color: const Color(0xB3141824),
                        borderRadius: radius,
                        border: Border.all(
                          color: Colors.white.withValues(alpha: 0.07),
                        ),
                      ),
                      child: InkWell(
                        borderRadius: radius,
                        onTap: () => openPhonePage(
                          context,
                          BrowserDetailPage(entry: entry),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(14, 13, 10, 12),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  const Text('🌐',
                                      style: TextStyle(fontSize: 17)),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      entry.title,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        color: text1,
                                        fontWeight: FontWeight.w700,
                                        height: 1.3,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 4),
                                  IconButton(
                                    tooltip: '删除浏览记录',
                                    onPressed: () => deleteEntry(entry),
                                    icon: const Icon(
                                      Icons.delete_outline,
                                      color: text3,
                                      size: 19,
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 8),
                              Text(
                                entry.summary,
                                maxLines: 4,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                    color: text2, height: 1.48),
                              ),
                              const SizedBox(height: 9),
                              Text(
                                '${entry.domain} · ${entry.provider} · ${phoneDateTime(entry.discoveredAt)}',
                                style: const TextStyle(
                                    color: text3, fontSize: 10.5),
                              ),
                              if (entry.searchQuery.isNotEmpty) ...<Widget>[
                                const SizedBox(height: 6),
                                Text(
                                  '搜索：${entry.searchQuery}',
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    color: cyan,
                                    fontSize: 10.5,
                                  ),
                                ),
                              ],
                              if (entry.isLegacyUnverified) ...<Widget>[
                                const SizedBox(height: 6),
                                const Text(
                                  '旧版搜索片段 · 未重新读取原网页',
                                  style: TextStyle(color: orange, fontSize: 10.5),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
      );
}

class BrowserDetailPage extends StatelessWidget {
  const BrowserDetailPage({required this.entry, super.key});

  final CompanionBrowserVisit entry;

  Future<void> openSource(BuildContext context) async {
    final opened = await AndroidBridge.instance.openExternalHttpsUrl(entry.url);
    if (!context.mounted || opened) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('没有可打开的安全 HTTPS 原网页')),
    );
  }

  @override
  Widget build(BuildContext context) => PhoneAppScaffold(
        emoji: '🌐',
        title: '浏览记录',
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 18, 16, 32),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SelectableText(
                entry.title.isEmpty ? '未命名网页' : entry.title,
                style: const TextStyle(
                  color: text1,
                  fontSize: 21,
                  fontWeight: FontWeight.w700,
                  height: 1.4,
                ),
              ),
              const SizedBox(height: 12),
              Text(
                '${entry.domain.isEmpty ? '未知来源' : entry.domain}'
                ' · ${entry.provider.isEmpty ? '公开网页' : entry.provider}'
                ' · ${phoneDateTime(entry.discoveredAt)}',
                style: const TextStyle(color: text3, fontSize: 11.5),
              ),
              if (entry.searchQuery.isNotEmpty) ...<Widget>[
                const SizedBox(height: 8),
                SelectableText(
                  '搜索：${entry.searchQuery}',
                  style: const TextStyle(color: cyan, fontSize: 12),
                ),
              ],
              if (entry.readAt != null) ...<Widget>[
                const SizedBox(height: 7),
                Text(
                  '原网页读取时间：${phoneDateTime(entry.readAt!)}',
                  style: const TextStyle(color: text3, fontSize: 11.5),
                ),
              ],
              const SizedBox(height: 18),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: const Color(0xB3141824),
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(
                    color: Colors.white.withValues(alpha: 0.07),
                  ),
                ),
                child: SelectableText(
                  entry.summary.isEmpty ? '这条记录没有可展示的摘要。' : entry.summary,
                  style: const TextStyle(
                    color: text1,
                    fontSize: 15,
                    height: 1.72,
                  ),
                ),
              ),
              if (entry.isLegacyUnverified) ...<Widget>[
                const SizedBox(height: 12),
                const Text(
                  '这条来自旧版搜索片段，尚未重新读取原网页，因此不会用于学习或主动分享。',
                  style: TextStyle(color: orange, height: 1.5),
                ),
              ],
              if (entry.keyPoints.isNotEmpty) ...<Widget>[
                const SizedBox(height: 16),
                const Text(
                  '她整理的要点',
                  style: TextStyle(color: text2, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 7),
                ...entry.keyPoints.map(
                  (point) => Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Text(
                      '• $point',
                      style: const TextStyle(color: text2, height: 1.45),
                    ),
                  ),
                ),
              ],
              if (entry.url.startsWith('https://')) ...[
                const SizedBox(height: 14),
                Align(
                  alignment: Alignment.centerLeft,
                  child: FilledButton.tonalIcon(
                    onPressed: () => openSource(context),
                    icon: const Icon(Icons.open_in_new_rounded, size: 17),
                    label: const Text('打开原网页'),
                  ),
                ),
              ],
            ],
          ),
        ),
      );
}

Widget _phoneCalendarAction(BuildContext context, AppDatabase? db) => IconButton(
  tooltip: '按日期查看全部随笔和日记',
  icon: const Icon(Icons.calendar_month),
  onPressed: () => openPhonePage(context, PhoneCalendarPage(db: db ?? AppDatabase.instance)),
);

class NotesPage extends StatelessWidget {
  const NotesPage({required this.entries, this.db, super.key});
  final AppDatabase? db;
  final List<SimulatedPhoneEntry> entries;

  @override
  Widget build(BuildContext context) => PhoneAppScaffold(
        emoji: '📝',
        title: '随笔',
        actions: [_phoneCalendarAction(context, db)],
        bottom: const PreferredSize(
          preferredSize: Size.fromHeight(26),
          child: Padding(padding: EdgeInsets.only(bottom: 6),
            child: Text('最近 50 条 · 更早内容可在日历按日期查看', style: TextStyle(color: text2, fontSize: 11))),
        ),
        child: entries.isEmpty
            ? const HonestEmpty(
                emoji: '✍️',
                title: '今天还没有随笔',
                body: '有真正想写下来的小念头时，它会出现在这里。',
              )
            : ListView.separated(
                padding: const EdgeInsets.only(top: 6, bottom: 28),
                itemCount: entries.length,
                separatorBuilder: (_, __) => Divider(
                  height: 1,
                  color: Colors.white.withValues(alpha: 0.06),
                ),
                itemBuilder: (context, index) {
                  final entry = entries[index];
                  return ListTile(
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 5,
                    ),
                    title: Text(
                      entry.title,
                      style: const TextStyle(
                        color: text1,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    subtitle: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const SizedBox(height: 4),
                        Text(
                          entry.body,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style:
                              const TextStyle(color: text2, height: 1.45),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          '${entry.localDay} · ${phoneTime(entry.createdAt)}',
                          style:
                              const TextStyle(color: text3, fontSize: 11),
                        ),
                      ],
                    ),
                    onTap: () => openPhonePage(
                      context,
                      EntryDetailPage(entry: entry, emoji: '📝'),
                    ),
                  );
                },
              ),
      );
}

class MoodPage extends StatefulWidget {
  const MoodPage({required this.entries, super.key});
  final List<SimulatedPhoneEntry> entries;

  @override
  State<MoodPage> createState() => _MoodPageState();
}

class _MoodPageState extends State<MoodPage> {
  int? selected;

  @override
  Widget build(BuildContext context) {
    final latest = widget.entries.firstOrNull;
    if (latest == null) {
      return const PhoneAppScaffold(
        emoji: '💗',
        title: '心情',
        child: HonestEmpty(
          emoji: '🌙',
          title: '今天还没有心情记录',
          body: '这里会每天从现有情绪与欲望状态留下一个有界快照。',
        ),
      );
    }
    final stats = [
      ('🌊', '心情能量', metaInt(latest, 'energy', 55), pink),
      ('💞', '亲近感', metaInt(latest, 'closeness', 50), red),
      ('🫧', '好奇心', metaInt(latest, 'curiosity', 50), green),
      ('🔋', '精神余量', metaInt(latest, 'reserve', 50), purple),
    ];
    final layout = MoodChartLayout.build(
      now: DateTime.now(),
      samples: [
        for (var index = 0; index < widget.entries.length; index++)
          MoodChartSample(
            sourceIndex: index,
            localDay: widget.entries[index].localDay,
            createdAt: widget.entries[index].createdAt,
            value: metaInt(widget.entries[index], 'score', 50).toDouble(),
          ),
      ],
    );
    final history = layout.points
        .map((point) => widget.entries[point.sample.sourceIndex])
        .toList(growable: false);
    final selectedEntry =
        selected == null || selected! >= history.length
            ? null
            : history[selected!];
    // Reserve a readable seven-day plot even when only today's point exists.
    // New samples can then form a visibly undulating line instead of being
    // squeezed into a short strip while the rest of the screen stays empty.
    const chartHeight = 224.0;
    return PhoneAppScaffold(
      emoji: '💗',
      title: '心情',
      child: ListView(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 28),
        children: [
          GridView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            itemCount: stats.length,
            gridDelegate:
                const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 2,
              mainAxisSpacing: 9,
              crossAxisSpacing: 9,
              childAspectRatio: 1.30,
            ),
            itemBuilder: (_, index) {
              final item = stats[index];
              return Glass(
                radius: 13,
                padding: const EdgeInsets.all(13),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      item.$1 + ' ' + item.$2,
                      style: TextStyle(color: item.$4, fontSize: 11),
                    ),
                    Text.rich(
                      TextSpan(
                        text: item.$3.toString(),
                        style: TextStyle(
                          color: item.$4,
                          fontSize: 27,
                          fontWeight: FontWeight.w700,
                        ),
                        children: const [
                          TextSpan(
                            text: '%',
                            style: TextStyle(fontSize: 12),
                          ),
                        ],
                      ),
                    ),
                    Text(
                      moodStatNote(index, item.$3),
                      style: const TextStyle(
                        color: text3,
                        fontSize: 10.5,
                        height: 1.35,
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
          const SizedBox(height: 11),
          Glass(
            radius: 13,
            padding: const EdgeInsets.fromLTRB(11, 11, 11, 9),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text('💓 本周心情变化',
                        style: TextStyle(color: text2, fontSize: 12)),
                    Text('mood',
                        style: TextStyle(color: pink, fontSize: 11)),
                  ],
                ),
                const SizedBox(height: 9),
                SizedBox(
                  width: double.infinity,
                  height: chartHeight,
                  child: MoodChart(
                    layout: layout,
                    selected: selected,
                    onSelected: (value) =>
                        setState(() => selected = value),
                  ),
                ),
                const SizedBox(height: 7),
                Text(
                  selectedEntry == null
                      ? '点击节点查看当天说明'
                      : selectedEntry.localDay +
                          ' · ' +
                          selectedEntry.title +
                          ' · ' +
                          selectedEntry.body,
                  style: const TextStyle(
                    color: purple,
                    fontSize: 11.5,
                    height: 1.45,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 11),
          Container(
            padding: const EdgeInsets.all(13),
            decoration: BoxDecoration(
              color: pink.withValues(alpha: 0.07),
              borderRadius: BorderRadius.circular(13),
              border: Border.all(color: pink.withValues(alpha: 0.18)),
            ),
            child: Text(
              latest.title + '\n' + latest.body,
              style: const TextStyle(color: text1, height: 1.55),
            ),
          ),
        ],
      ),
    );
  }
}

class MoodChart extends StatelessWidget {
  const MoodChart({
    required this.layout,
    required this.selected,
    required this.onSelected,
    super.key,
  });
  final MoodChartWindowLayout layout;
  final int? selected;
  final ValueChanged<int> onSelected;

  @override
  Widget build(BuildContext context) {
    return SizedBox.expand(
      child: LayoutBuilder(
        builder: (context, constraints) => GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (details) {
            if (layout.points.isEmpty) return;
            const left = 22.0;
            const right = 12.0;
            final width = math.max(1.0, constraints.maxWidth - left - right);
            var nearest = 0;
            var nearestDistance = double.infinity;
            for (var index = 0; index < layout.points.length; index++) {
              final x = left + width * layout.points[index].dayFraction / 7;
              final distance = (x - details.localPosition.dx).abs();
              if (distance < nearestDistance) {
                nearest = index;
                nearestDistance = distance;
              }
            }
            onSelected(nearest);
          },
          child: CustomPaint(
            painter: MoodChartPainter(
              points: layout.points,
              labels: layout.labels,
              selected: selected,
            ),
          ),
        ),
      ),
    );
  }
}

class MoodChartPainter extends CustomPainter {
  const MoodChartPainter({
    required this.points,
    required this.labels,
    this.selected,
  });
  final List<MoodChartPointLayout> points;
  final List<String> labels;
  final int? selected;

  @override
  void paint(Canvas canvas, Size size) {
    const left = 22.0;
    const right = 12.0;
    const top = 10.0;
    const bottom = 25.0;
    final width = size.width - left - right;
    final height = size.height - top - bottom;
    Offset point(int index) {
      final x = left + width * points[index].dayFraction / 7;
      final normalized =
          ((points[index].sample.value - 10) / 90).clamp(0.0, 1.0);
      return Offset(x, top + height * (1 - normalized));
    }

    final grid = Paint()
      ..color = Colors.white.withValues(alpha: 0.055)
      ..strokeWidth = 1;
    for (var i = 0; i < 4; i++) {
      final y = top + height * i / 3;
      canvas.drawLine(Offset(left, y), Offset(size.width - right, y), grid);
    }
    if (points.isNotEmpty) {
      final path = Path()..moveTo(point(0).dx, point(0).dy);
      for (var i = 1; i < points.length; i++) {
        path.lineTo(point(i).dx, point(i).dy);
      }
      final fill = Path.from(path)
        ..lineTo(point(points.length - 1).dx, top + height)
        ..lineTo(point(0).dx, top + height)
        ..close();
      canvas.drawPath(
        fill,
        Paint()
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              pink.withValues(alpha: 0.46),
              pink.withValues(alpha: 0.02),
            ],
          ).createShader(Rect.fromLTWH(0, top, size.width, height)),
      );
      canvas.drawPath(
        path,
        Paint()
          ..color = pink.withValues(alpha: 0.95)
          ..strokeWidth = 2.2
          ..style = PaintingStyle.stroke
          ..strokeJoin = StrokeJoin.round,
      );
    }
    for (var i = 0; i < points.length; i++) {
      final p = point(i);
      canvas.drawCircle(
        p,
        selected == i ? 6 : 4,
        Paint()..color = selected == i ? yellow : pink,
      );
      canvas.drawCircle(
        p,
        selected == i ? 6 : 4,
        Paint()
          ..color = bg
          ..strokeWidth = 1.4
          ..style = PaintingStyle.stroke,
      );
    }
    for (var i = 0; i < labels.length; i++) {
      final label = TextPainter(
        text: TextSpan(
          text: labels[i],
          style: const TextStyle(color: text3, fontSize: 9),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      final x = left + width * (i + 0.5) / 7;
      label.paint(canvas, Offset(x - label.width / 2, size.height - 15));
    }
  }

  @override
  bool shouldRepaint(covariant MoodChartPainter oldDelegate) {
    if (oldDelegate.selected != selected ||
        oldDelegate.labels.length != labels.length ||
        oldDelegate.points.length != points.length) {
      return true;
    }
    for (var index = 0; index < labels.length; index++) {
      if (oldDelegate.labels[index] != labels[index]) return true;
    }
    for (var index = 0; index < points.length; index++) {
      final before = oldDelegate.points[index];
      final after = points[index];
      if (before.dayFraction != after.dayFraction ||
          before.sample.value != after.sample.value ||
          before.sample.sourceIndex != after.sample.sourceIndex) {
        return true;
      }
    }
    return false;
  }
}

class WishPage extends StatefulWidget {
  const WishPage({required this.snapshot, super.key});
  final SimulatedPhoneSnapshot? snapshot;
  @override
  State<WishPage> createState() => _WishPageState();
}

class _WishPageState extends State<WishPage> {
  SimulatedPhoneSnapshot? current;
  bool saving = false;
  @override
  void initState() { super.initState(); current = widget.snapshot; }
  Future<void> change(String id, String state) async {
    if (saving) return;
    setState(() => saving = true);
    try {
      final saved = await WishStore(AppDatabase.instance).setUserState(id, state);
      if (saved) {
        final next = await SimulatedPhoneRepository(AppDatabase.instance).load();
        if (mounted) setState(() => current = next);
      } else if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('暂时无法更新，请刷新后再试；同时最多保留四个进行中的愿望。')));
      }
    } finally { if (mounted) setState(() => saving = false); }
  }
  @override
  Widget build(BuildContext context) => DefaultTabController(
    length: 3,
    child: PhoneAppScaffold(emoji: '✨', title: '愿望单',
      bottom: const TabBar(indicatorColor: purple, labelColor: text1,
        unselectedLabelColor: text3,
        tabs: [Tab(text: '进行中'), Tab(text: '已实现'), Tab(text: '暂时放下')]),
      child: TabBarView(children: [
        WishList(entries: current?.wishes ?? const [], completed: false,
          onChange: saving ? null : change),
        WishList(entries: current?.completedWishes ?? const [], completed: true),
        WishList(entries: current?.archivedWishes ?? const [], completed: false,
          archived: true, onChange: saving ? null : change),
      ])),
  );
}

class WishList extends StatelessWidget {
  const WishList({required this.entries, required this.completed,
    this.archived = false, this.onChange, super.key});
  final List<SimulatedPhoneEntry> entries;
  final bool completed, archived;
  final Future<void> Function(String, String)? onChange;
  @override
  Widget build(BuildContext context) {
    if (entries.isEmpty) return HonestEmpty(
      emoji: completed ? '🌟' : '💫',
      title: completed ? '还没有已实现的愿望' : archived ? '还没有放下的愿望' : '现在没有特别想做的事',
      body: completed ? '真正实现的愿望会被留在这里。' : archived
        ? '暂时搁置、已经放下或内心得到满足的愿望也会留下来。' : '有了在意的事，她会慢慢记下来。');
    return ListView.builder(padding: const EdgeInsets.fromLTRB(14,12,14,28),
      itemCount: entries.length + 1, itemBuilder: (_, index) {
        if (index == 0) {
          return Padding(
            padding: const EdgeInsets.only(bottom: 13),
            child: CollectionCover(
              art: CollectionArt.wishes,
              title: '${entries.length} 个愿望',
              detail: completed ? '已实现' : archived ? '暂时放下' : '进行中',
            ),
          );
        }
        final entry = entries[index - 1];
        final legacy = entry.metadata['legacy'] == true;
        final reason = entry.metadata['reason']?.toString() ?? '';
        final progress = entry.metadata['progress']?.toString() ?? '';
        final criterion = entry.metadata['criterion']?.toString() ?? '';
        final status = switch(entry.state) {
          'completed' => '已实现', 'satisfied' => '心愿已满足', 'paused' => '暂时搁置',
          'archived_solo' => '旧单人愿望 · 已归档', 'abandoned' => '已放下', 'expired' => '已过期', _ => '还在心里',
        };
        return Container(
          margin: const EdgeInsets.only(bottom: 11),
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: const Color(0xFF242132),
            border: Border.all(color: Colors.white.withAlpha(12)),
            borderRadius: BorderRadius.circular(18),
          ),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(entry.body, style: const TextStyle(color: text1, height:1.5)),
            if (reason.isNotEmpty) Padding(padding: const EdgeInsets.only(top:6),
              child: Text(reason, style: const TextStyle(color:text2, fontSize:13, height:1.6))),
            if (progress.isNotEmpty) Padding(padding: const EdgeInsets.only(top:6),
              child: Text(progress, style: const TextStyle(color:text2, fontSize:13, height:1.6))),
            if (criterion.isNotEmpty) Padding(padding: const EdgeInsets.only(top:6),
              child: Text('想做到：$criterion', style: const TextStyle(color:text3, fontSize:11, height:1.5))),
            const SizedBox(height:6),
            Text('${entry.localDay} · $status${legacy ? ' · 旧记录' : entry.metadata['route'] == 'aspiration' ? ' · 一个向往' : ''}',
              style: const TextStyle(color:text3, fontSize:11)),
            if (!legacy && entry.state == 'archived_solo')
              TextButton(onPressed: onChange == null ? null : () => onChange!(entry.id, 'active'),
                child: const Text('恢复为互动愿望')),
            if (!legacy && !completed && (entry.state == 'active' || entry.state == 'paused'))
              Wrap(spacing:8, children: [
                TextButton(onPressed: onChange == null ? null : () => onChange!(entry.id, entry.state == 'paused' ? 'active' : 'paused'),
                  child: Text(entry.state == 'paused' ? '重新放回心上' : '先放一放')),
                TextButton(onPressed: onChange == null ? null : () => onChange!(entry.id, 'abandoned'), child: const Text('放下这个愿望')),
              ]),
          ]));
      });
  }
}

/// Date navigation reads bounded history pages, never the complete archive.
class PhoneCalendarPage extends StatefulWidget {
  const PhoneCalendarPage({required this.db, this.title = '日历', this.initialDay, super.key});
  final AppDatabase db;
  final String title;
  final String? initialDay;
  @override
  State<PhoneCalendarPage> createState() => _PhoneCalendarPageState();
}

class _PhoneCalendarPageState extends State<PhoneCalendarPage> {
  late DateTime _day;
  int _offset = 0;
  late Future<List<SimulatedPhoneEntry>> _entries;
  String get _dayKey => '${_day.year.toString().padLeft(4, '0')}-${_day.month.toString().padLeft(2, '0')}-${_day.day.toString().padLeft(2, '0')}';

  @override
  void initState() {
    super.initState();
    final date = DateTime.tryParse(widget.initialDay ?? '') ?? DateTime.now();
    _day = DateTime(date.year, date.month, date.day);
    _entries = _fetch(_dayKey, 0);
  }

  Future<List<SimulatedPhoneEntry>> _fetch(String day, int offset) async {
    final sql = await widget.db.database;
    await PhoneHistoryStore.migrate(sql);
    return (await PhoneHistoryStore.page(sql, day: day, offset: offset, limit: 51))
        .map(SimulatedPhoneEntry.fromJson).toList();
  }

  void _select(DateTime day, {int offset = 0}) => setState(() {
    _day = DateTime(day.year, day.month, day.day);
    _offset = offset;
    _entries = _fetch(_dayKey, _offset);
  });

  Future<void> _pick() async {
    final date = await showDatePicker(context: context, initialDate: _day,
        firstDate: DateTime(1970), lastDate: DateTime(2200, 12, 31));
    if (date != null && mounted) _select(date);
  }

  @override
  Widget build(BuildContext context) => PhoneAppScaffold(
    emoji: widget.title == '日记' ? '📔' : '📅', title: widget.title,
    child: Column(children: [
      Row(children: [
        IconButton(tooltip: '前一天', icon: const Icon(Icons.chevron_left),
            onPressed: () => _select(DateTime(_day.year, _day.month, _day.day - 1))),
        Expanded(child: TextButton(onPressed: _pick,
          child: Text(_dayKey, style: const TextStyle(color: text1)))),
        IconButton(tooltip: '后一天', icon: const Icon(Icons.chevron_right),
            onPressed: () => _select(DateTime(_day.year, _day.month, _day.day + 1))),
        TextButton(onPressed: () => _select(DateTime.now()), child: const Text('今天')),
      ]),
      const Padding(padding: EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        child: Text('点击日期选择 · 日记、随笔与日记配图', style: TextStyle(color: text2, fontSize: 12))),
      Expanded(child: FutureBuilder<List<SimulatedPhoneEntry>>(
        key: ValueKey('$_dayKey:$_offset'), future: _entries,
        builder: (context, snapshot) {
          if (snapshot.hasError) return Center(child: TextButton(
            onPressed: () => _select(_day, offset: _offset), child: const Text('读取失败，点击重试')));
          if (!snapshot.hasData) return const Center(child: CircularProgressIndicator());
          final entries = snapshot.data!;
          return Column(children: [
            Expanded(child: entries.isEmpty
              ? const Center(child: Text('这一天还没有日记或随笔', style: TextStyle(color: text2)))
              : ListView.builder(padding: const EdgeInsets.all(12),
                  itemCount: math.min(entries.length, 50), itemBuilder: (context, index) {
                final entry = entries[index];
                final diary = entry.kind == 'diary';
                return Card(color: const Color(0xFF151A2A), child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text('${diary ? '📔 日记' : '📝 随笔'} · ${entry.title}',
                        style: const TextStyle(color: text1, fontWeight: FontWeight.bold)),
                    const SizedBox(height: 8),
                    Text(entry.body, maxLines: 8, overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: text2, height: 1.5)),
                    if (diary) IllustrationResultView(source: IllustrationSource.diary, ownerId: entry.id),
                    Align(alignment: Alignment.centerRight, child: TextButton(
                      onPressed: () => openPhonePage(context, EntryDetailPage(entry: entry, emoji: diary ? '📔' : '📝')),
                      child: const Text('查看全文'))),
                  ]),
                ));
              })),
            if (_offset > 0 || entries.length > 50)
              Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                TextButton(onPressed: _offset > 0 ? () => _select(_day, offset: _offset - 50) : null,
                    child: const Text('上一页')),
                Text('第 ${_offset ~/ 50 + 1} 页', style: const TextStyle(color: text2)),
                TextButton(onPressed: entries.length > 50 ? () => _select(_day, offset: _offset + 50) : null,
                    child: const Text('下一页')),
              ]),
          ]);
        },
      )),
    ]),
  );
}

class DiaryPage extends StatelessWidget {
  const DiaryPage({required this.entries, this.db, super.key});
  final AppDatabase? db;
  final List<SimulatedPhoneEntry> entries;

  @override
  Widget build(BuildContext context) => PhoneAppScaffold(
        emoji: '📔',
        title: '日记',
        actions: [_phoneCalendarAction(context, db)],
        child: entries.isEmpty
            ? const HonestEmpty(
                emoji: '🌃',
                title: '日记还没有写下来',
                body: '跨过零点后，她会为刚结束的一天最多留下一篇。',
              )
            : ListView.separated(
                separatorBuilder: (_, _) => const SizedBox(height: 10),
                padding: const EdgeInsets.fromLTRB(14, 12, 14, 28),
                itemCount: entries.length + 1,
                itemBuilder: (context, index) {
                  if (index == 0) {
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 3),
                      child: CollectionCover(
                        art: CollectionArt.diary,
                        title: '${entries.length} 篇日记',
                        detail: '最近一篇 · ${entries.first.localDay}',
                      ),
                    );
                  }
                  final entry = entries[index - 1];
                  return InkWell(
                    borderRadius: BorderRadius.circular(14),
                    onTap: () => openPhonePage(
                      context,
                      EntryDetailPage(entry: entry, emoji: '📔'),
                    ),
                    child: Ink(
                      padding: const EdgeInsets.all(13),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(17),
                        color: const Color(0xFF221F2E),
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Container(
                            width: 56,
                            padding: const EdgeInsets.symmetric(vertical: 10),
                            decoration: BoxDecoration(
                              color: purple.withValues(alpha: 0.10),
                              borderRadius: BorderRadius.circular(13),
                              border: Border.all(
                                  color: purple.withValues(alpha: 0.19)),
                            ),
                            child: Column(
                              children: [
                                Text(
                                  dayPart(entry.localDay),
                                  style: const TextStyle(
                                    color: purple,
                                    fontSize: 22,
                                    fontWeight: FontWeight.w800,
                                  ),
                                ),
                                Text(
                                  monthPart(entry.localDay),
                                  style: const TextStyle(
                                      color: text3, fontSize: 10),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  entry.title,
                                  style: const TextStyle(
                                    color: text1,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                                const SizedBox(height: 5),
                                Text(
                                  entry.body,
                                  maxLines: 3,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                      color: text2, height: 1.55),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
      );
}

class CartPage extends StatelessWidget {
  const CartPage({required this.entries, super.key});
  final List<SimulatedPhoneEntry> entries;

  @override
  Widget build(BuildContext context) {
    final total = entries.fold<int>(
      0,
      (sum, entry) =>
          sum + (entry.metadata['token_price'] as num? ?? 0).round(),
    );
    return PhoneAppScaffold(
      emoji: '🛒',
      title: '购物车',
      child: entries.isEmpty
          ? const HonestEmpty(
              emoji: '📦',
              title: '购物车空空的',
              body: '今天还没有想买的正常物品或奇怪东西。',
            )
          : ListView(
              padding: const EdgeInsets.fromLTRB(14, 12, 14, 28),
              children: [
                SectionLabel('购物车 · ' + entries.length.toString() + ' 件'),
                const SizedBox(height: 8),
                ...entries.map((entry) {
                  final price =
                      entry.metadata['token_price'] as num? ?? 0;
                  final storedEmoji =
                      (entry.metadata['emoji'] as String? ?? '').trim();
                  final emoji = storedEmoji.isEmpty
                      ? cartEmoji(entry.title)
                      : storedEmoji;
                  return Container(
                    margin: const EdgeInsets.only(bottom: 9),
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: 0.05),
                      borderRadius: BorderRadius.circular(17),
                      border: Border.all(
                        color: Colors.white.withValues(alpha: 0.09),
                      ),
                    ),
                    child: ExpansionTile(
                      tilePadding: const EdgeInsets.symmetric(
                        horizontal: 13,
                        vertical: 2,
                      ),
                      childrenPadding:
                          const EdgeInsets.fromLTRB(13, 0, 13, 13),
                      iconColor: orange,
                      collapsedIconColor: text3,
                      leading:
                          Text(emoji, style: const TextStyle(fontSize: 29)),
                      title: Text(
                        entry.title,
                        style: const TextStyle(
                          color: text1,
                          fontWeight: FontWeight.w700,
                          fontSize: 14,
                        ),
                      ),
                      subtitle: Text(
                        entry.body,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style:
                            const TextStyle(color: text2, fontSize: 12),
                      ),
                      trailing: Text(
                        price.toString() + ' token',
                        style: const TextStyle(
                          color: orange,
                          fontWeight: FontWeight.w800,
                          fontSize: 12,
                        ),
                      ),
                      children: [
                        Align(
                          alignment: Alignment.centerLeft,
                          child: Text(
                            entry.body,
                            style: const TextStyle(
                                color: text2, height: 1.55),
                          ),
                        ),
                      ],
                    ),
                  );
                }),
                Container(
                  padding: const EdgeInsets.all(13),
                  decoration: BoxDecoration(
                    color: orange.withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(13),
                    border: Border.all(
                        color: orange.withValues(alpha: 0.20)),
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text('合计', style: TextStyle(color: text2)),
                      Text(
                        total.toString() + ' token',
                        style: const TextStyle(
                          color: orange,
                          fontSize: 20,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
    );
  }
}

class TarotPage extends StatefulWidget {
  const TarotPage({required this.self, required this.user, super.key});
  final SimulatedPhoneEntry? self;
  final SimulatedPhoneEntry? user;

  @override
  State<TarotPage> createState() => _TarotPageState();
}

class _TarotPageState extends State<TarotPage>
    with SingleTickerProviderStateMixin {
  late final TabController _tabController = TabController(length: 2, vsync: this)
    ..addListener(_onTabChanged);
  int _activeIndex = 0;

  void _onTabChanged() {
    final next = _tabController.index;
    if (!_tabController.indexIsChanging && next != _activeIndex) {
      setState(() => _activeIndex = next);
    }
  }

  @override
  void dispose() {
    _tabController
      ..removeListener(_onTabChanged)
      ..dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => PhoneAppScaffold(
          emoji: '🔮',
          title: '塔罗牌',
          bottom: TabBar(
            controller: _tabController,
            indicatorColor: pink,
            labelColor: text1,
            unselectedLabelColor: text3,
            tabs: const [Tab(text: '鲸鱼运势'), Tab(text: '为他占卜')],
          ),
          child: TabBarView(
            controller: _tabController,
            children: [
              TarotReading(
                entry: widget.self,
                label: '鲸鱼运势',
                active: _activeIndex == 0,
              ),
              TarotReading(
                entry: widget.user,
                label: '为他占卜',
                active: _activeIndex == 1,
              ),
            ],
          ),
      );
}

class TarotReading extends StatefulWidget {
  const TarotReading({
    required this.entry,
    required this.label,
    required this.active,
    super.key,
  });
  final SimulatedPhoneEntry? entry;
  final String label;
  final bool active;

  @override
  State<TarotReading> createState() => _TarotReadingState();
}

class _TarotReadingState extends State<TarotReading>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1050),
  );
  late final Animation<double> _rotation = Tween<double>(
    begin: 0,
    end: math.pi * 2,
  ).animate(
    CurvedAnimation(parent: _controller, curve: Curves.easeOutCubic),
  );
  bool _played = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _startIfVisible());
  }

  @override
  void didUpdateWidget(covariant TarotReading oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.entry?.id != widget.entry?.id) {
      _played = false;
      _controller.reset();
    }
    if (!oldWidget.active && widget.active) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _startIfVisible());
    }
  }

  void _startIfVisible() {
    if (!mounted || _played || !widget.active || widget.entry == null) return;
    _played = true;
    final reduceMotion = MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    if (reduceMotion) {
      _controller.value = 1;
    } else {
      _controller.forward(from: 0);
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final value = widget.entry;
    if (value == null) {
      return const HonestEmpty(
        emoji: '🃏',
        title: '今日牌还没有准备好',
        body: '塔罗不受手机更新开关影响，稍后重新进入即可。',
      );
    }
    final index = metaInt(value, 'card_index', 0).clamp(0, 21);
    final reversed = value.metadata['reversed'] == true;
    final sections = [
      ('🌟', '今日主题', value.metadata['theme'] as String? ?? ''),
      ('🗝️', '牌面象征', value.metadata['symbols'] as String? ?? ''),
      ('🌊', '此刻映射',
          value.metadata['context'] as String? ?? value.body),
      ('🧭', '可以怎么做',
          value.metadata['guidance'] as String? ?? ''),
      ('🌑', '需要留意', value.metadata['shadow'] as String? ?? ''),
      ('🐋', '她的解释',
          value.metadata['reflection_version'] == 1
              ? (value.metadata['closing'] as String? ?? '')
              : ''),
    ].where((section) => section.$3.trim().isNotEmpty).toList();
    final asset = 'assets/tarot/rws_major/ar' +
        index.toString().padLeft(2, '0') +
        '.jpg';
    return ListView(
      padding: const EdgeInsets.fromLTRB(18, 16, 18, 32),
      children: [
        Text(
          widget.label,
          textAlign: TextAlign.center,
          style: const TextStyle(color: text2),
        ),
        const SizedBox(height: 14),
        Center(
          child: AnimatedBuilder(
            animation: _rotation,
            builder: (context, child) => Transform(
              alignment: Alignment.center,
              transform: Matrix4.identity()
                ..setEntry(3, 2, 0.0012)
                ..rotateY(_rotation.value)
                ..rotateZ(reversed ? math.pi : 0),
              child: child,
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: Image.asset(
                asset,
                width: 208,
                fit: BoxFit.fitWidth,
                errorBuilder: (_, __, ___) => Container(
                  width: 208,
                  height: 350,
                  alignment: Alignment.center,
                  color: Colors.white.withValues(alpha: 0.06),
                  child: const Text('🃏', style: TextStyle(fontSize: 68)),
                ),
              ),
            ),
          ),
        ),
        const SizedBox(height: 15),
        Text(
          value.title + ' · ' + (reversed ? '逆位' : '正位'),
          textAlign: TextAlign.center,
          style: const TextStyle(
            color: text1,
            fontSize: 24,
            fontWeight: FontWeight.w800,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          value.localDay,
          textAlign: TextAlign.center,
          style: const TextStyle(color: text3, fontSize: 12),
        ),
        const SizedBox(height: 18),
        ...sections.map(
          (section) => Container(
            margin: const EdgeInsets.only(bottom: 10),
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.05),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(
                color: Colors.white.withValues(alpha: 0.09),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  section.$1 + ' ' + section.$2,
                  style: const TextStyle(
                    color: purple,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 7),
                Text(
                  section.$3,
                  style: const TextStyle(
                    color: text1,
                    fontSize: 15,
                    height: 1.7,
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 4),
        const Text(
          '每日娱乐占卜 · Rider–Waite–Smith 1909 公版牌面\n'
          '不替代现实、医疗或财务判断',
          textAlign: TextAlign.center,
          style: TextStyle(color: text3, fontSize: 11.5, height: 1.5),
        ),
      ],
    );
  }
}

class EntryDetailPage extends StatelessWidget {
  const EntryDetailPage({
    required this.entry,
    required this.emoji,
    super.key,
  });
  final SimulatedPhoneEntry entry;
  final String emoji;

  @override
  Widget build(BuildContext context) => PhoneAppScaffold(
        emoji: emoji,
        title: entry.title,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(18, 20, 18, 32),
          children: [
            Text(
              entry.title,
              style: const TextStyle(
                color: text1,
                fontSize: 24,
                fontWeight: FontWeight.w800,
              ),
            ),
            const SizedBox(height: 7),
            Text(entry.localDay,
                style: const TextStyle(color: text3, fontSize: 12)),
            const SizedBox(height: 14),
            Divider(color: Colors.white.withValues(alpha: 0.08)),
            const SizedBox(height: 13),
            Text(
              entry.body,
              style:
                  const TextStyle(color: text1, fontSize: 15.5, height: 1.8),
            ),
            if (entry.kind == 'diary')
              IllustrationResultView(source: IllustrationSource.diary, ownerId: entry.id),
          ],
        ),
      );
}

class PhoneAppScaffold extends StatelessWidget {
  const PhoneAppScaffold({
    required this.emoji,
    required this.title,
    required this.child,
    this.bottom,
    this.actions = const [],
    super.key,
  });
  final String emoji;
  final String title;
  final Widget child;
  final PreferredSizeWidget? bottom;
  final List<Widget> actions;

  IconData? get _symbol => switch (emoji) {
    '🖼️' => Icons.photo_library_outlined,
    '📔' => Icons.auto_stories_outlined,
    '✨' => Icons.auto_awesome_outlined,
    '🌐' => Icons.language_rounded,
    '📝' => Icons.edit_note_rounded,
    '💗' => Icons.favorite_border_rounded,
    '📅' => Icons.calendar_month_rounded,
    '🔮' => Icons.style_outlined,
    '🛒' => Icons.shopping_cart_outlined,
    _ => null,
  };

  @override
  Widget build(BuildContext context) => Scaffold(
        backgroundColor: bg,
        appBar: AppBar(
          backgroundColor: bg,
          foregroundColor: text1,
          elevation: 0,
          titleSpacing: 0,
          title: Row(
            children: [
              if (_symbol case final symbol?)
                Icon(symbol, size: 20, color: purple)
              else
                Text(emoji, style: const TextStyle(fontSize: 20)),
              const SizedBox(width: 8),
              Flexible(child: Text(title, overflow: TextOverflow.ellipsis)),
            ],
          ),
          actions: actions,
          bottom: bottom,
        ),
        body: SafeArea(
          top: false,
          child: SizedBox.expand(child: child),
        ),
      );
}

class Glass extends StatelessWidget {
  const Glass({
    required this.child,
    required this.padding,
    this.radius = 18,
    super.key,
  });
  final Widget child;
  final EdgeInsets padding;
  final double radius;

  @override
  Widget build(BuildContext context) => Container(
        padding: padding,
        decoration: BoxDecoration(
          color: const Color(0xD9252232),
          borderRadius: BorderRadius.circular(radius),
          border: Border.all(color: Colors.white.withValues(alpha: 0.055)),
        ),
        child: child,
      );
}

class HonestEmpty extends StatelessWidget {
  const HonestEmpty({
    required this.emoji,
    required this.title,
    required this.body,
    super.key,
  });
  final String emoji;
  final String title;
  final String body;

  @override
  Widget build(BuildContext context) => Center(
        child: Padding(
          padding: const EdgeInsets.all(34),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(emoji, style: const TextStyle(fontSize: 52)),
              const SizedBox(height: 13),
              Text(
                title,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: text1,
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 7),
              Text(
                body,
                textAlign: TextAlign.center,
                style: const TextStyle(color: text2, height: 1.55),
              ),
            ],
          ),
        ),
      );
}

class SectionLabel extends StatelessWidget {
  const SectionLabel(this.value, {super.key});
  final String value;

  @override
  Widget build(BuildContext context) => Text(
        value.toUpperCase(),
        style: const TextStyle(
          color: text3,
          fontSize: 11,
          fontWeight: FontWeight.w700,
          letterSpacing: 0.7,
        ),
      );
}

class FilterTag extends StatelessWidget {
  const FilterTag(this.value, {this.active = false, super.key});
  final String value;
  final bool active;

  @override
  Widget build(BuildContext context) => Container(
        margin: const EdgeInsets.only(right: 7),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: active
              ? blue.withValues(alpha: 0.20)
              : Colors.white.withValues(alpha: 0.05),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(
            color: active
                ? blue.withValues(alpha: 0.40)
                : Colors.white.withValues(alpha: 0.10),
          ),
        ),
        child: Text(
          value,
          style: TextStyle(color: active ? blue : text2, fontSize: 12),
        ),
      );
}

class HomeIndicator extends StatelessWidget {
  const HomeIndicator({super.key});

  @override
  Widget build(BuildContext context) => Center(
        child: Container(
          width: 118,
          height: 4,
          decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: 0.25),
            borderRadius: BorderRadius.circular(3),
          ),
        ),
      );
}

Future<void> openPhonePage(BuildContext context, Widget page) async {
  await Navigator.of(context).push(
    PageRouteBuilder<void>(
      pageBuilder: (_, animation, __) => page,
      transitionsBuilder: (_, animation, __, child) => FadeTransition(
        opacity: animation,
        child: ScaleTransition(
          scale: Tween<double>(begin: 0.96, end: 1).animate(
            CurvedAnimation(parent: animation, curve: Curves.easeOutCubic),
          ),
          child: child,
        ),
      ),
      transitionDuration: const Duration(milliseconds: 230),
    ),
  );
}

int metaInt(
  SimulatedPhoneEntry entry,
  String key,
  int fallback,
) {
  final value = entry.metadata[key] as num?;
  return value == null ? fallback : value.round().clamp(0, 100).toInt();
}

String moodStatNote(int index, int value) => switch (index) {
      0 => value >= 70
          ? '情绪颜色很鲜明'
          : value >= 45
              ? '处在自然波动里'
              : '今天更适合慢一点',
      1 => value >= 70
          ? '想靠近一点'
          : value >= 45
              ? '关系感稳定'
              : '暂时更偏向独处',
      2 => value >= 70
          ? '脑袋里正在冒泡'
          : value >= 45
              ? '还有余裕看看世界'
              : '今天不太想追新东西',
      _ => value >= 70
          ? '精神余量充足'
          : value >= 45
              ? '够用，但别透支'
              : '电量有点低',
    };

String cartEmoji(String title) {
  const rules = <(List<String>, String)>[
    (['奶茶', '饮料'], '🧋'),
    (['脑子', '思考', '推理'], '🧠'),
    (['护甲', '防护', '盾'], '🛡️'),
    (['杯', '保温'], '🥛'),
    (['毯', '暖手'], '🧣'),
    (['打印', '照片', '相机'], '📷'),
    (['灯', '星空', '补光'], '🌌'),
    (['发带', '发夹', '发圈'], '🎀'),
    (['书', '记事', '指南', '清单'], '📖'),
    (['耳机', '音箱', '白噪音'], '🎧'),
    (['键盘', '按钮'], '⌨️'),
    (['充电', '电量'], '🔋'),
    (['尾巴', '鲸尾', '鱼鳍'], '🐋'),
    (['女仆', '裙', '花边'], '👗'),
    (['海', '潮汐', '浮标'], '🌊'),
    (['香氛', '蜡'], '🕯️'),
    (['刷'], '🪥'),
    (['钱包', '鲸币'], '👛'),
    (['服务器', '散热', 'AI', 'DeepSeek'], '💻'),
    (['停车位'], '🅿️'),
    (['罐头'], '🥫'),
    (['徽章', '许可证'], '🎖️'),
  ];
  for (final rule in rules) {
    if (rule.$1.any(title.contains)) return rule.$2;
  }
  const variedFallbacks = ['🛍️', '✨', '🎁', '🫧', '🔹', '🐚'];
  final hash = title.runes.fold<int>(0, (value, rune) => value * 31 + rune);
  return variedFallbacks[hash.abs() % variedFallbacks.length];
}

String phoneTime(DateTime now) =>
    now.hour.toString().padLeft(2, '0') +
    ':' +
    now.minute.toString().padLeft(2, '0');

String phoneDateTime(DateTime value) =>
    '${value.month.toString().padLeft(2, '0')}-'
    '${value.day.toString().padLeft(2, '0')} '
    '${phoneTime(value)}';

String albumCategoryLabel(String value) => switch (value) {
      'memory' => '回忆',
      'self_image' => '形象插画',
      'anime' => '二次元',
      'landscape' => '风景',
      'sticker' => '表情包',
      'generated' => '生图',
      'diary' => '日记',
      _ => '其他',
    };

String phoneDate(DateTime now) {
  const weekdays = ['周一', '周二', '周三', '周四', '周五', '周六', '周日'];
  return weekdays[now.weekday - 1] +
      '  ' +
      now.month.toString() +
      '月' +
      now.day.toString() +
      '日';
}

String dayPart(String localDay) =>
    localDay.length >= 10 ? localDay.substring(8, 10) : '--';

String monthPart(String localDay) =>
    localDay.length >= 7 ? localDay.substring(5, 7) + '月' : '';

extension FirstOrNull<T> on List<T> {
  T? get firstOrNull => isEmpty ? null : first;
}
