import 'package:ai_companion_localfirst/features/valley/valley_link_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'r2981_valley_consent_test.dart' show Console;
import 'valley_fishing_test.dart' show original;

void main() {
  for (final replacement in [
    'same resident',
    'another resident',
    'same save on another branch',
  ]) {
    testWidgets('a play confirmation cannot follow a rebind to $replacement', (
      tester,
    ) async {
      final console = Console();
      final device = console.d;
      await device.bind();
      final epoch = await device.link.bindingEpoch();
      await tester.pumpWidget(
        MaterialApp(
          home: ValleyLinkPage(link: device.link, play: console.play),
        ),
      );
      await tester.pumpAndSettle();
      Future<void> tap(String label) async {
        final button = find.text(label);
        await tester.ensureVisible(button);
        await tester.pumpAndSettle();
        await tester.tap(button);
        await tester.pumpAndSettle();
      }

      await tap('允许自主游玩');
      await device.link.disconnect();
      device.row = {
        ...original,
        if (replacement == 'another resident')
          'residentId': 'test-resident-002',
        if (replacement.endsWith('branch'))
          'branch': 'b1234567-1234-1234-1234-123456789def',
      };
      await device.bind();
      expect(await device.link.bindingEpoch(), isNot(epoch));
      await tap('确认允许');
      expect(await console.play.enabled(), isFalse);
      expect(console.actions, isEmpty);
      expect(console.permit, isNull);
      expect(find.text('允许自主游玩'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
}
