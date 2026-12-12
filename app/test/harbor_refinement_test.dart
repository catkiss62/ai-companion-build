import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/presentation/app_theme.dart';
import 'package:ai_companion_localfirst/core/presentation/twilight_harbor.dart';
import 'package:ai_companion_localfirst/core/presentation/whale_motion.dart';
import 'package:ai_companion_localfirst/features/fishbowl/fishbowl_page.dart';
import 'package:ai_companion_localfirst/features/lens/lens_entry.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _CachedTrip extends Fake implements IslandService {
  final now = DateTime.utc(2026, 12, 12, 6).millisecondsSinceEpoch;
  int refreshes = 0;
  String state = 'paused';
  bool enabled = true;
  bool stale = true;

  @override
  Future<Map<String, dynamic>> current() async => {
    'id': 'island-test',
    'name': '浅浅',
    'binding': 'offline',
    'enabled': enabled,
    'state': state,
    'now': '在书店',
    'synced': now,
    'nowAt': now,
    'spent': '0.09',
    'piggy': '1.03',
    'stale': stale,
    'balanceAt': now,
    'missing': ['约定'],
    'bondsAt': now,
    'orders': [
      {'category': 'photo', 'state': 'pending', 'n': 1},
    ],
    'socialCap': '1.00',
    'socialLeft': '0.25',
    'promises': [
      {'what': '看皮影戏', 'who': '阿鱼', 'when': '今晚七点'},
    ],
    'meets': [
      {'what': '去海边', 'who': '星星', 'state': '等回话', 'due': now},
    ],
  };

  @override
  Future<void> refresh(String nonce) async {
    refreshes++;
    throw const IslandError('网络暂时断开');
  }

  @override
  Future<List<Map<String, Object?>>> day(String nonce, int daysAgo) async => [
    {'at': now, 'detail': '看新书', 'label': '已完成', 'spent': '0.09'},
    {'at': now, 'detail': '租一条小船', 'label': '没办成', 'spent': ''},
  ];
}

Widget _narrow(Widget child, {bool reduced = false}) => MaterialApp(
  theme: CompanionAppTheme.dark(),
  builder: (context, view) => MediaQuery(
    data: MediaQuery.of(
      context,
    ).copyWith(textScaler: const TextScaler.linear(1.35), disableAnimations: reduced),
    child: WhaleMotionHost(child: view!),
  ),
  home: child,
);

void main() {
  setUp(() {
    final initial = WhaleMotion.preference.value;
    addTearDown(() => WhaleMotion.preference.value = initial);
  });

  testWidgets('motion preference and system settings leave the static harbor visible', (
    tester,
  ) async {
    final paints = find.descendant(
      of: find.byType(TwilightHarbor),
      matching: find.byType(CustomPaint),
    );
    WhaleMotion.preference.value = true;
    await tester.pumpWidget(_narrow(const TwilightHarbor()));
    await tester.pump(const Duration(milliseconds: 5050));
    expect(paints, findsNWidgets(2));
    WhaleMotion.preference.value = false;
    await tester.pumpAndSettle();
    expect(paints, findsOneWidget);
    await tester.pumpWidget(_narrow(const TwilightHarbor(), reduced: true));
    WhaleMotion.preference.value = true;
    await tester.pumpAndSettle();
    expect(paints, findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('lens selection remains reachable on a narrow screen with enlarged text', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(320, 568));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final starts = <bool>[];
    await tester.pumpWidget(
      _narrow(
        LensEntry(
          onStart: (travel) async {
            starts.add(travel);
          },
        ),
        reduced: true,
      ),
    );
    await tester.ensureVisible(find.text('随行'));
    await tester.tap(find.text('随行'));
    await tester.pumpAndSettle();
    expect(starts, isEmpty);
    await tester.ensureVisible(find.text('开始随行'));
    await tester.tap(find.text('开始随行'));
    await tester.pumpAndSettle();
    expect(starts, [true]);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'offline activity retains both appointment types, stale alerts, orders and receipts',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(320, 690));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      WhaleMotion.preference.value = false;
      final service = _CachedTrip();
      await tester.pumpWidget(_narrow(FishbowlPage(service: service)));
      await tester.pumpAndSettle();
      expect(find.text('网络暂时断开'), findsOneWidget);
      expect(find.textContaining('主人已在岛服暂停'), findsOneWidget);
      expect(find.textContaining('关系约定上次核实'), findsOneWidget);
      Future<void> reveal(Finder finder) async {
        await tester.scrollUntilVisible(finder, 140, scrollable: find.byType(Scrollable).first);
        await tester.pumpAndSettle();
        expect(finder, findsOneWidget);
        expect(tester.takeException(), isNull);
      }

      await reveal(find.text('看皮影戏'));
      await reveal(find.text('去海边'));
      await reveal(find.textContaining('岛服旧数据'));
      await tester.tap(find.text('饭票余额'));
      await tester.pumpAndSettle();
      await reveal(find.textContaining('当日可用'));
      await reveal(find.textContaining('普通照片 · 1 单'));
      await reveal(find.text('看新书'));
      await reveal(find.text('没办成'));
      expect(service.refreshes, 1);
    },
  );

  testWidgets('cached island activity never claims a live connection after refresh failure or opt-out', (tester) async {
    WhaleMotion.preference.value = false;
    for (final enabled in [true, false]) {
      final service = _CachedTrip()
        ..state = 'in_town'
        ..enabled = enabled
        ..stale = false;
      await tester.pumpWidget(_narrow(FishbowlPage(key: ValueKey(enabled), service: service)));
      await tester.pumpAndSettle();
      expect(find.textContaining('上次同步时在线'), findsOneWidget);
      expect(find.textContaining('已在线'), findsNothing);
      expect(service.refreshes, enabled ? 1 : 0);
    }
  });
}
