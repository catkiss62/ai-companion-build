import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ai_companion_localfirst/features/singing/singing_backdrop.dart';
import 'package:ai_companion_localfirst/features/singing/singing_service.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_song_voice.dart';
import 'support/singing_wave.dart';

void main() {
  test(
    'one WAV carries performance, QQ strips it, deleting WAV leaves nothing',
    () async {
      final dir = Directory.systemTemp.createTempSync();
      addTearDown(() => dir.deleteSync(recursive: true));
      final pcm = testSingingWave(channels: 2);
      final data = Uint8List(pcm.length + 22)..setAll(0, pcm);
      ByteData.sublistView(data)
        ..setUint32(4, data.length - 8, Endian.little)
        ..setUint32(pcm.length, 0x77686c31)
        ..setUint32(pcm.length + 4, 13, Endian.little);
      final file = File('${dir.path}/song.wav')..writeAsBytesSync(data);
      expect(await SingingService.waveDuration(file), 100);
      expect(QqSongWave.read(file), pcm);
      file.writeAsBytesSync(data.sublist(0, data.length - 1));
      expect(await SingingService.waveDuration(file), isNull);
      file.deleteSync();
      expect(dir.listSync(), isEmpty);
    },
  );

  testWidgets(
    'reveals original stage through both routes and preserves scroll',
    (tester) async {
      final nav = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: nav,
          home: const Scaffold(body: Text('stage')),
        ),
      );
      nav.currentState!.push(
        SingingBackdropRoute(
          builder: (_) => const Scaffold(body: Text('capabilities')),
        ),
      );
      await tester.pumpAndSettle();
      final scroll = ScrollController();
      nav.currentState!.push(
        SingingBackdropRoute(
          builder: (_) => Scaffold(
            body: ListView.builder(
              controller: scroll,
              itemCount: 100,
              itemExtent: 50,
              itemBuilder: (_, i) => Text('track$i'),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      scroll.jumpTo(600);
      expect(find.text('stage'), findsNothing);
      singingBackdrop.value = true;
      await tester.pumpAndSettle();
      expect(find.text('stage'), findsOneWidget);
      expect(TickerMode.of(tester.element(find.text('stage'))), isTrue);
      expect(find.byType(ListView), findsNothing);
      singingBackdrop.value = false;
      await tester.pumpAndSettle();
      expect(scroll.offset, 600);
      expect(find.text('stage'), findsNothing);
      await tester.pumpWidget(const SizedBox());
      scroll.dispose();
    },
  );
}
