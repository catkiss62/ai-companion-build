import 'dart:async';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/features/fishbowl/fishbowl_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final dismiss in [false, true]) {
    testWidgets('single order check on narrow display, dismiss=$dismiss', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(320, 640));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      const item = IslandPendingOrder(
        ref: 'local_ref_not_shown',
        orderId: 'server_order_not_shown',
        heldMicros: 250000,
        isSprite: false,
        label: '普通照片',
        status: '已受理，等待结算',
        day: '2026-12-13',
      );
      final active = Completer<String>();
      final checks = <String>[];
      var loads = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MediaQuery(
              data: const MediaQueryData(textScaler: TextScaler.linear(1.35)),
              child: IslandOrderReviewSheet(
                readOrders: () async => ++loads == 1 ? [item] : [],
                recheck: (ref) {
                  checks.add(ref);
                  return active.future;
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(checks, isEmpty);
      expect(find.textContaining(item.ref), findsNothing);
      expect(find.textContaining(item.orderId), findsNothing);
      expect(find.textContaining('¥0.25'), findsOneWidget);
      final button = find.text('核对这笔');
      await tester.ensureVisible(button);
      await tester.pumpAndSettle();
      await tester.tap(button);
      await tester.tap(button);
      await tester.pump();
      expect(checks, [item.ref]);
      if (dismiss) await tester.pumpWidget(const SizedBox.shrink());
      active.complete('已核实本单');
      await tester.pumpAndSettle();
      expect(loads, dismiss ? 1 : 2);
      if (!dismiss) {
        expect(find.text('已核实本单'), findsOneWidget);
        expect(find.textContaining('普通照片'), findsNothing);
      }
      expect(tester.takeException(), isNull);
    });
  }
}
