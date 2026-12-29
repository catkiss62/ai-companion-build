import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:ai_companion_localfirst/features/phone/album_detail_preview.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  final reads = <String>[];
  const missing = ValueKey('missing');
  File file(String name) => File('${root.path}/$name');

  Future<void> png(String name, int w, int h) async {
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawColor(const ui.Color(0xFF2C80A4), ui.BlendMode.src);
    final picture = recorder.endRecording();
    final image = await picture.toImage(w, h);
    try {
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      await file(name).writeAsBytes(bytes!.buffer.asUint8List());
    } finally {
      image.dispose();
      picture.dispose();
    }
  }

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('detail_test_');
    await png('portable', 175, 256);
    await png('old', 832, 1216);
    await png('large', 3200, 1600);
    await png('fresh', 1000, 625);
    await png('tiny', 110, 110);
    await file('broken').writeAsBytes([1, 2, 3]);
  });
  tearDownAll(() => root.delete(recursive: true));
  setUp(reads.clear);

  Widget card({String thumb='portable', String? original='old', double dpr=2,
      String rev='slot', Future<File> Function(String)? resolve}) {
    return MediaQuery(
      data: MediaQueryData(devicePixelRatio:dpr),
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: Center(child: SizedBox.square(dimension:500,
          child: AlbumDetailPreview(
            revision: rev, thumbnail: thumb, original: original,
            fileFor: resolve ?? (name) async {reads.add(name); return file(name);},
            missing: const SizedBox(key:missing),
          ),
        )),
      ),
    );
  }

  Future<ui.Image?> decoded(WidgetTester tester) async {
    for (var i=0; i<150; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds:20)));
      await tester.pump();
      if (find.byKey(missing).evaluate().isNotEmpty) return null;
      final raw = tester.widgetList<RawImage>(find.byType(RawImage));
      if (raw.isNotEmpty && raw.single.image != null) return raw.single.image;
    }
    fail('Detail did not finish resolving');
  }

  testWidgets('a valid 256 px portable file upgrades without writing or reloading on tag edits', (tester) async {
    final before = file('portable').readAsBytesSync();
    await tester.pumpWidget(card());
    final image = (await decoded(tester))!;
    expect(image.height,1000);
    expect(image.width,closeTo(1000 * 832 / 1216,1));
    expect(reads,['portable','old']);
    await tester.pumpWidget(card());
    await tester.pump();
    expect(reads,['portable','old']);
    expect(file('portable').readAsBytesSync(),before);
    expect(root.listSync(),hasLength(6));
  });

  testWidgets('actual pixels choose the source and bound a large landscape decode', (tester) async {
    await tester.pumpWidget(card(thumb:'fresh',original:'large',dpr:3));
    expect((await decoded(tester))!.width,1000);
    expect(reads,['fresh']);
    reads.clear();
    await tester.pumpWidget(card(original:'large',dpr:0.5));
    expect((await decoded(tester))!.height,250);
    expect(reads,['portable']);
    await tester.pumpWidget(card(original:'large',dpr:3));
    final image = (await decoded(tester))!;
    expect((image.width,image.height),(1000,500));
    expect(reads,['portable','portable','large']);
  });

  testWidgets('missing, corrupt and smaller originals keep a working preview', (tester) async {
    for (final name in <String?>[null,'gone','broken','tiny','portable']) {
      reads.clear();
      await tester.pumpWidget(card(original:name));
      expect((await decoded(tester))!.height,256,reason:name);
      if (name == 'portable' || name == null) expect(reads,['portable']);
    }
    await tester.pumpWidget(card(original:'old',rev:'recovered'));
    expect((await decoded(tester))!.height,1000);
  });

  testWidgets('broken or missing preview uses original, both missing show the placeholder', (tester) async {
    for (final name in ['gone','broken','']) {
      await tester.pumpWidget(card(thumb:name,dpr:1));
      expect((await decoded(tester))!.height,500);
    }
    await tester.pumpWidget(card(thumb:'gone',original:'broken'));
    expect(await decoded(tester),isNull);
    expect(find.byKey(missing),findsOneWidget);
  });

  testWidgets('reopening checks the same path again after a missing original returns', (tester) async {
    final repaired = file('repaired');
    try {
      await tester.pumpWidget(card(original:'repaired'));
      expect((await decoded(tester))!.height,256);
      await tester.pumpWidget(const SizedBox.shrink());
      file('old').copySync(repaired.path);
      await tester.pumpWidget(card(original:'repaired'));
      expect((await decoded(tester))!.height,1000);
    } finally {
      if (repaired.existsSync()) repaired.deleteSync();
    }
  });

  testWidgets('a cached path reused in another save must show the new image', (tester) async {
    final slot = file('slot');
    try {
      file('portable').copySync(slot.path);
      await tester.pumpWidget(card(thumb:'slot',original:null,rev:'before'));
      expect((await decoded(tester))!.height,256);
      final before = tester.widget<Image>(find.byType(Image)).image;
      file('fresh').copySync(slot.path);
      await tester.pumpWidget(card(thumb:'slot',original:null,rev:'after'));
      expect((await decoded(tester))!.width,1000);
      expect(tester.widget<Image>(find.byType(Image)).image,isNot(equals(before)));
    } finally {
      if (slot.existsSync()) slot.deleteSync();
    }
  });

  testWidgets('same paths rebind on restore and ignore the previous late file', (tester) async {
    final gate = Completer<File>();
    await tester.pumpWidget(card(thumb:'shared',original:null,resolve:(_)=>gate.future));
    await tester.pumpWidget(card(thumb:'shared',original:null,rev:'new',resolve:(_) async => file('fresh')));
    expect((await decoded(tester))!.width,1000);
    gate.complete(file('portable'));
    await tester.pump();
    expect((await decoded(tester))!.width,1000);
    expect(tester.takeException(),isNull);
  });
}
