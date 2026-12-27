import 'package:ai_companion_localfirst/core/storage/generated_image_library.dart';
import 'package:ai_companion_localfirst/features/phone/album_delete_dialog.dart';
import 'package:ai_companion_localfirst/features/transfer/generated_library_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _Library extends Fake implements GeneratedImageLibrary {
  bool available = true;
  bool on = false;
  bool album = false;
  int selected = 0;
  int scans = 0;
  bool fail = false;

  @override
  Future<bool> get supported async => available;

  @override
  Future<bool> get enabled async => on;

  @override
  Future<bool> get albumEnabled async => album;

  @override
  Future<void> setEnabled(bool value) async {
    if (fail) throw StateError('unavailable');
    on = value;
    if (!value) album = false;
  }

  @override
  Future<void> setAlbumEnabled(bool value) async {
    if (!on || fail) throw StateError('unavailable');
    album = value;
  }

  @override
  Future<({int total, int saved, int failed})> sync({bool verify = false}) async {
    if (verify) scans++;
    return (total: 3, saved: 2, failed: 1);
  }

  @override
  Future<bool> pickDirectory() async {
    selected++;
    return true;
  }
}

Future<void> _tap(WidgetTester tester, String label) async {
  await tester.scrollUntilVisible(find.text(label), 100, scrollable: find.byType(Scrollable).first);
  await tester.pumpAndSettle();
  await tester.tap(find.text(label));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('unsupported platform only offers ordinary backups', (tester) async {
    final library = _Library()..available = false;
    await tester.pumpWidget(MaterialApp(home: GeneratedLibraryPage(library: library)));
    await tester.pumpAndSettle();
    expect(find.textContaining('Android 10'), findsOneWidget);
    expect(find.text('自动保存生图原图'), findsNothing);
    expect(find.text('同时保存相册收藏'), findsNothing);
    expect(find.text('保存轻量备份'), findsNothing);
  });

  testWidgets('library opt-in and directory access are independent on a narrow screen', (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 660));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final library = _Library();
    await tester.pumpWidget(MaterialApp(home: GeneratedLibraryPage(library: library)));
    await tester.pumpAndSettle();
    expect(library.on, isFalse);
    expect(tester.widget<SwitchListTile>(
      find.widgetWithText(SwitchListTile, '同时保存相册收藏'),
    ).onChanged, isNull);
    expect(library.scans, 0);
    expect(library.selected, 0);
    await tester.scrollUntilVisible(
      find.text('保存轻量备份'), 100, scrollable: find.byType(Scrollable).first,
    );
    final save = tester.widget<FilledButton>(find.widgetWithText(FilledButton, '保存轻量备份'));
    expect(save.onPressed, isNull);
    await _tap(tester, '重新选择图片库目录');
    expect(library.selected, 1);
    expect(library.on, isFalse);
    expect(library.album, isFalse);
    expect(library.scans, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('collecting older and new album images requires separate opt-in', (tester) async {
    final library = _Library()..on = true;
    const albumTitle = '同时保存相册收藏';
    SwitchListTile albumSwitch() => tester.widget<SwitchListTile>(
      find.widgetWithText(SwitchListTile, albumTitle),
    );
    Future<void> tap(String title) async {
      await tester.tap(find.text(title));
      await tester.pumpAndSettle();
    }
    await tester.pumpWidget(MaterialApp(home: GeneratedLibraryPage(library: library)));
    await tester.pumpAndSettle();
    expect(albumSwitch().value, isFalse);
    await tap('核对并补存');
    expect(library.album, isFalse);
    expect(find.textContaining('生图去重后共 3 张'), findsOneWidget);

    library.fail = true;
    await tap(albumTitle);
    expect(find.textContaining('操作未完成'), findsOneWidget);
    expect(albumSwitch().value, isFalse);
    library.fail = false;
    await tap(albumTitle);
    expect(library.album, isTrue);
    expect(albumSwitch().value, isTrue);
    expect(find.textContaining('补存已有收藏'), findsOneWidget);
    await tap('核对并补存');
    expect(find.textContaining('生图与相册收藏去重后共 3 张'), findsOneWidget);
    expect(library.scans, 2);

    await tap('自动保存生图原图');
    expect(library.album, isFalse);
    expect(albumSwitch().onChanged, isNull);
    await tap('自动保存生图原图');
    expect(albumSwitch().value, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('reopening reflects album consent and allows disabling it alone', (tester) async {
    final library = _Library()
      ..on = true
      ..album = true;
    await tester.pumpWidget(MaterialApp(home: GeneratedLibraryPage(library: library)));
    await tester.pumpAndSettle();
    final tile = find.widgetWithText(SwitchListTile, '同时保存相册收藏');
    expect(tester.widget<SwitchListTile>(tile).value, isTrue);
    await tester.tap(tile);
    await tester.pumpAndSettle();
    expect(library.on, isTrue);
    expect(library.album, isFalse);
    expect(tester.widget<SwitchListTile>(tile).value, isFalse);
    expect(library.scans, 0);
  });

  testWidgets('switch failure is recoverable and only the explicit action requests a light export', (tester) async {
    final library = _Library()..fail = true;
    bool? requested;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              requested = await Navigator.of(context).push<bool>(
                MaterialPageRoute<bool>(builder: (_) => GeneratedLibraryPage(library: library)),
              );
            },
            child: const Text('打开'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('自动保存生图原图'));
    await tester.pumpAndSettle();
    expect(find.textContaining('操作未完成'), findsOneWidget);
    expect(library.on, isFalse);
    library.fail = false;
    await tester.tap(find.text('自动保存生图原图'));
    await tester.pumpAndSettle();
    expect(library.on, isTrue);
    await tester.tap(find.text('核对并补存'));
    await tester.pumpAndSettle();
    expect(library.scans, 1);
    expect(find.textContaining('有 1 张未核实'), findsOneWidget);
    expect(requested, isNull);
    await _tap(tester, '保存轻量备份');
    expect(requested, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('album deletion requires an explicit choice every time for a managed file', (tester) async {
    var managed = false;
    AlbumDeleteChoice? result;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              result = await showDialog<AlbumDeleteChoice>(
                context: context,
                builder: (_) => AlbumDeleteDialog(managedCopy: managed),
              );
            },
            child: const Text('打开'),
          ),
        ),
      ),
    ));
    Future<void> tap(String label) async {
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
    }
    await tap('打开');
    expect(find.text('同时删除图片库副本'), findsNothing);
    await tap('删除');
    expect(result, AlbumDeleteChoice.album);
    managed = true;
    await tap('打开');
    await tap('同时删除图片库副本');
    await tap('取消');
    expect(result, isNull);
    await tap('打开');
    await tap('删除');
    expect(result, AlbumDeleteChoice.album);
    await tap('打开');
    await tap('同时删除图片库副本');
    await tap('删除');
    expect(result, AlbumDeleteChoice.albumAndLibrary);
    expect(tester.takeException(), isNull);
  });
}
