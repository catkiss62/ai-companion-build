import 'dart:io';

import 'package:ai_companion_localfirst/core/valley/valley_fishing.dart';
import 'package:ai_companion_localfirst/core/valley/valley_sharing.dart';
import 'package:flutter_test/flutter_test.dart';
import 'valley_fishing_test.dart' show Device, failure, original;

void main() {
  for (final replaced in [false, true]) {
    test('binding invalidated at publication, superseded=$replaced', () async {
      final device = Device();
      var active = true;
      String? newer;
      final link = ValleyFishingLink(
        query: () async => original,
        scope: () async => device.owner,
        readToken: () async => device.token,
        writeToken: (token) async {
          device.token = token;
          if (token == null) return;
          active = false;
          if (replaced) {
            await device.link.disconnect();
            await device.bind();
            newer = device.token!;
          }
        },
      );
      await expectLater(
        link.inspect(
          currentTurn: () async => active,
          confirm: (_, _) async => true,
        ),
        failure('interrupted'),
      );
      expect(device.token, newer);
      expect(await link.binding(), replaced ? isNotNull : isNull);
    });
  }

  for (final replaced in [false, true]) {
    test(
      'interrupted share grant at publication, superseded=$replaced',
      () async {
        final directory = await Directory.systemTemp.createTemp('share-grant-');
        addTearDown(() => directory.delete(recursive: true));
        final device = Device();
        await device.bind();
        final sharing = ValleySharing.inject(
          device.link,
          () async => directory,
        );
        final grant = File('${directory.path}/valley-share-v1');
        String? newer;
        Future<bool> current() async {
          if (!await grant.exists()) return true;
          if (replaced && newer == null) {
            await sharing.disable();
            await sharing.enable(
              includeResults: false,
              current: () async => true,
            );
            newer = await grant.readAsString();
          }
          return false;
        }

        await expectLater(
          sharing.enable(includeResults: false, current: current),
          failure('interrupted'),
        );
        expect(
          await sharing.mode(),
          replaced ? ValleyShareMode.fishing : ValleyShareMode.off,
        );
        if (replaced) {
          expect(await grant.readAsString(), newer);
        } else {
          expect(await directory.list().toList(), isEmpty);
        }
      },
    );
  }
}
