import 'dart:async';

import 'package:ai_companion_localfirst/core/valley/valley_fishing.dart';
import 'package:ai_companion_localfirst/core/valley/valley_notebook.dart';
import 'package:ai_companion_localfirst/features/valley/valley_link_page.dart';
import 'package:ai_companion_localfirst/features/valley/valley_notebook_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'valley_fishing_test.dart' show Device;

const _text = '有空去看看那条龙，遇到后可以拍给我看。';

class _Book implements ValleyNotebook {
  _Book(this.identity);

  String identity;
  String version = 'private-version';
  int reads = 0;
  int deletions = 0;
  bool denied = false;
  Completer<void>? wait;
  final notes = [
    ValleyNote(id: 'private-key', kind: 'suggestion', text: _text,
        createdAt: DateTime(2027, 1, 1, 8, 5)),
  ];

  @override
  Future<ValleyNotebookSnapshot> read({required Future<bool> Function() current}) async {
    reads++;
    final copy = ValleyNotebookSnapshot(identity: identity, version: version,
        items: List<ValleyNote>.unmodifiable(notes));
    await wait?.future;
    if (denied) throw const FishingFailure('disabled');
    return copy;
  }

  @override
  Future<bool> delete(ValleyNotebookSnapshot snapshot, ValleyNote entry,
      {required Future<bool> Function() current}) async {
    deletions++;
    if (!await current() || snapshot.identity != identity || snapshot.version != version) {
      return false;
    }
    return notes.remove(entry);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  Future<void> tap(WidgetTester tester, Finder target) async {
    await tester.ensureVisible(target);
    await tester.pumpAndSettle();
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  void background(WidgetTester tester) {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  }

  testWidgets('R29.9.5 notebook only opens on demand, narrow screen, confirm before deletion',
      (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final d = Device();
    final book = _Book('unbound');
    await tester.pumpWidget(MaterialApp(home: ValleyLinkPage(link: d.link, notebook: book)));
    await tester.pumpAndSettle();
    expect(find.text('山谷记事本'), findsNothing);
    await tap(tester, find.text('核对并绑定'));
    expect(find.textContaining('自动记忆整理'), findsOneWidget);
    await tap(tester, find.text('确认绑定'));
    book.identity = (await d.link.binding())!;
    expect(book.reads, 0);
    // At 320 px the record chips wrap. Scroll the real list so Flutter
    // constructs the tile before asking ensureVisible for its element.
    await tester.scrollUntilVisible(find.text('山谷记事本'), 180,
        scrollable: find.byType(Scrollable).first);
    await tester.pumpAndSettle();
    expect(book.reads, 0);
    await tap(tester, find.text('山谷记事本'));
    expect(book.reads, 1);
    expect(find.text('当前绑定 · 1 条'), findsOneWidget);
    expect(find.text(book.notes.single.label), findsOneWidget);
    expect(find.text('主聊 · 2027-01-01 08:05'), findsOneWidget);
    expect(find.text(_text), findsOneWidget);
    expect(find.textContaining('private-'), findsNothing);
    expect(find.textContaining(book.identity), findsNothing);
    await tap(tester, find.byTooltip('删除这条笔记'));
    expect(find.textContaining('游戏进度都会保留'), findsOneWidget);
    await tap(tester, find.text('取消'));
    expect(book.deletions, 0);
    await tap(tester, find.byTooltip('删除这条笔记'));
    await tap(tester, find.text('确认删除'));
    expect(book.deletions, 1);
    expect(book.reads, 2);
    expect(find.text(_text), findsNothing);
    expect(find.text('当前绑定 · 0 条'), findsOneWidget);
    expect(await d.link.binding(), book.identity);
    expect(d.factReads, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('R29.9.5 stale confirmation, revoked grant and switched binding leave no excerpt',
      (tester) async {
    final book = _Book('current');
    await tester.pumpWidget(MaterialApp(home: ValleyNotebookPage(notebook: book, identity: 'current')));
    await tester.pumpAndSettle();
    await tap(tester, find.byTooltip('删除这条笔记'));
    book.version = 'changed';
    await tap(tester, find.text('确认删除'));
    expect(book.notes, hasLength(1));
    expect(find.textContaining('未删除'), findsOneWidget);
    expect(find.text(_text), findsNothing);
    await tap(tester, find.text('重新读取'));
    expect(find.text(_text), findsOneWidget);
    book.denied = true;
    await tap(tester, find.byTooltip('重新读取'));
    expect(find.text(_text), findsNothing);
    expect(find.text(const FishingFailure('disabled').message), findsOneWidget);
    book.denied = false;
    book.identity = 'new-resident';
    await tap(tester, find.text('重新读取'));
    expect(find.text(_text), findsNothing);
    expect(find.text(const FishingFailure('changed').message), findsOneWidget);
  });

  testWidgets('R29.9.5 a late load and a dialog from a hidden page cannot act on return',
      (tester) async {
    final book = _Book('current')..wait = Completer<void>();
    await tester.pumpWidget(MaterialApp(home: ValleyNotebookPage(notebook: book, identity: 'current')));
    expect(book.reads, 1);
    background(tester);
    book.wait!.complete();
    await tester.pumpAndSettle();
    expect(find.text(_text), findsNothing);
    expect(book.reads, 1);
    await tap(tester, find.text('重新读取'));
    await tap(tester, find.byTooltip('删除这条笔记'));
    background(tester);
    await tester.pumpAndSettle();
    await tap(tester, find.text('确认删除'));
    expect(book.deletions, 0);
    expect(find.text(_text), findsNothing);
    expect(book.reads, 2);
    expect(tester.takeException(), isNull);
  });
}
