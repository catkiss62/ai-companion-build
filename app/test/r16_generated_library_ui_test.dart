import 'package:ai_companion_localfirst/core/storage/generated_image_library.dart';
import 'package:ai_companion_localfirst/features/phone/album_delete_dialog.dart';
import 'package:ai_companion_localfirst/features/transfer/generated_library_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _Library extends Fake implements GeneratedImageLibrary {
  bool available = true;
  bool on = false;
  int selected = 0;
  int scans = 0;
  int recoveries = 0;
  bool fail = false;
  List<ImageLibraryFailure> failures = [ImageLibraryFailure.access];

  @override
  Future<bool> get supported async => available;

  @override
  Future<bool> get enabled async => on;

  @override
  Future<void> setEnabled(bool value) async {
    if (fail) throw StateError('unavailable');
    on = value;
  }

  @override
  Future<ImageLibraryCheck> checkAndRecover({
    void Function(ImageLibraryFailure)? onFailure,
  }) async {
    recoveries++;
    if (!on) return (copies: null, found: 2, missing: 1);
    scans++;
    if (scans == 1) {
      for (final cause in failures) {
        onFailure?.call(cause);
      }
    }
    final result = scans == 1
        ? (total: 2 + failures.length, saved: 2, repaired: 1, failed: failures.length)
        : (total: 3, saved: 3, repaired: 0, failed: 0);
    return (copies: result, found: 0, missing: 0);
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
    expect(find.text('自动保存相册原图'), findsNothing);
    expect(find.byType(SwitchListTile), findsNothing);
    expect(find.text('保存轻量备份'), findsNothing);
  });

  testWidgets('library opt-in and directory access are independent on a narrow screen', (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 660));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final library = _Library();
    await tester.pumpWidget(MaterialApp(home: GeneratedLibraryPage(library: library)));
    await tester.pumpAndSettle();
    expect(library.on, isFalse);
    expect(find.byType(SwitchListTile), findsOneWidget);
    expect(find.text('自动保存相册原图'), findsOneWidget);
    expect(find.textContaining('共享目录'), findsOneWidget);
    expect(library.scans, 0);
    expect(library.selected, 0);
    expect(find.text('保存轻量备份'), findsNothing);
    await _tap(tester, '核对并找回原图');
    expect(library.recoveries, 1);
    expect(find.textContaining('找回 2 张原图'), findsOneWidget);
    expect(find.textContaining('1 张只有预览'), findsOneWidget);
    await _tap(tester, '重新选择图片库目录');
    expect(library.selected, 1);
    expect(library.on, isFalse);
    expect(library.scans, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('one switch covers generation, backfill and saved chat and web images', (tester) async {
    final library = _Library();
    await tester.pumpWidget(MaterialApp(home: GeneratedLibraryPage(library: library)));
    await tester.pumpAndSettle();
    final tile = find.byType(SwitchListTile);
    expect(tile, findsOneWidget);
    expect(tester.widget<SwitchListTile>(tile).value, isFalse);
    expect(find.textContaining('生图和相册已收藏的聊天图、网页图'), findsOneWidget);
    expect(find.textContaining('未收藏的聊天附件不保存'), findsOneWidget);
    await tester.tap(tile);
    await tester.pumpAndSettle();
    expect(library.on, isTrue);
    expect(tester.widget<SwitchListTile>(tile).value, isTrue);
    expect(find.textContaining('补存已有图片'), findsOneWidget);
    expect(find.text('保存轻量备份'), findsNothing);
    await _tap(tester, '核对、补存并找回');
    expect(find.textContaining('去重后共 3 张，已有 1 张，本次补存 1 张'), findsOneWidget);
    expect(find.textContaining('有 1 张未核实'), findsOneWidget);
    expect(find.textContaining('1 张缺少访问权限，请重新选择图片库目录'), findsOneWidget);
    expect(library.scans, 1);
    await _tap(tester, '核对、补存并找回');
    expect(find.textContaining('已有 3 张，本次补存 0 张'), findsOneWidget);
    expect(find.textContaining('未核实'), findsNothing);
    expect(find.textContaining('缺少访问权限'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a mixed failure summary groups counts without extra controls', (tester) async {
    final library = _Library()
      ..on = true
      ..failures = [
        ImageLibraryFailure.unreadable,
        ImageLibraryFailure.write,
        ImageLibraryFailure.unreadable,
        ImageLibraryFailure.source,
        ImageLibraryFailure.unknown,
      ];
    await tester.pumpWidget(MaterialApp(home: GeneratedLibraryPage(library: library)));
    await tester.pumpAndSettle();
    await _tap(tester, '核对、补存并找回');
    expect(find.textContaining('有 5 张未核实'), findsOneWidget);
    expect(find.textContaining('2 张无法读取目录或已有副本'), findsOneWidget);
    expect(find.textContaining('1 张写入或回读失败'), findsOneWidget);
    expect(find.textContaining('1 张在 App 内缺少可用原图'), findsOneWidget);
    expect(find.textContaining('1 张核对失败'), findsOneWidget);
    expect(find.textContaining('缺少访问权限'), findsNothing);
    expect(find.byType(SwitchListTile), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('reopening keeps one enabled switch and opting out disables backup', (tester) async {
    final library = _Library()..on = true;
    await tester.pumpWidget(MaterialApp(home: GeneratedLibraryPage(library: library)));
    await tester.pumpAndSettle();
    final tile = find.byType(SwitchListTile);
    expect(tester.widget<SwitchListTile>(tile).value, isTrue);
    await tester.tap(tile);
    await tester.pumpAndSettle();
    expect(library.on, isFalse);
    expect(tester.widget<SwitchListTile>(tile).value, isFalse);
    expect(find.textContaining('现有图片库副本仍保留'), findsOneWidget);
    expect(find.text('核对、补存并找回'), findsNothing);
    expect(find.text('核对并找回原图'), findsOneWidget);
    expect(library.scans, 0);
  });

  testWidgets('switch failure is recoverable and leaving the page never exports', (tester) async {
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
    await tester.tap(find.text('自动保存相册原图'));
    await tester.pumpAndSettle();
    expect(find.textContaining('操作未完成'), findsOneWidget);
    expect(library.on, isFalse);
    library.fail = false;
    await tester.tap(find.text('自动保存相册原图'));
    await tester.pumpAndSettle();
    expect(library.on, isTrue);
    await _tap(tester, '核对、补存并找回');
    expect(library.scans, 1);
    expect(find.textContaining('有 1 张未核实'), findsOneWidget);
    expect(requested, isNull);
    expect(find.text('保存轻量备份'), findsNothing);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('打开'), findsOneWidget);
    expect(requested, isNull);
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
