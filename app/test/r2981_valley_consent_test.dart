import 'package:ai_companion_localfirst/core/valley/valley_play.dart';
import 'package:ai_companion_localfirst/features/valley/valley_link_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'valley_fishing_test.dart' show Device, failure;

class Console {
  final d=Device();
  String? permit;
  String task='';
  String phase='ready';
  String reason='';
  int sequence=5, used=0, limit=2, releases=0;
  bool cancel=false, disarmAfterStatus=false;
  void Function()? afterGrantWrite;
  final actions=<String>[];
  late final play=ValleyPlay.inject(d.link,() async {
    final value=permit;
    if (disarmAfterStatus && actions.isNotEmpty && actions.last=='status') {
      disarmAfterStatus=false;
      permit=null;
    }
    return value;
  },(p) async {
    permit=p;
    if (p!=null && !p.startsWith('!')) afterGrantWrite?.call();
  },(request) async {
    expect(request.keys,unorderedEquals(['saveId','branch','residentId','action','task','sequence']));
    final action=request['action'] as String;
    actions.add(action);
    if (action=='start') {
      task=request['task'] as String;
      phase='starting';
      if (cancel) permit=null;
    }
    if (phase=='disabled') return {'version':1,'phase':'disabled','enabled':false,'reason':'disabled'};
    return {'version':1,'phase':phase,'task':task,'enabled':true,'blocked':reason=='notifications',
      'accepted':action=='start','sequence':sequence,'reason':reason,'date':'2026-12-31',
      'used':used,'limit':limit,'progress':false,'minutes':0,'calls':0,'day':1};
  },release:()async{releases++;});
  Future<ValleyPlayState> enable() async {
    await d.bind();
    return play.enable(current:()async=>true);
  }
}

void main() {
  for (final reason in ['background','rebind','newer','interrupted']) {
    test('autonomous permit cannot survive $reason during publication',() async {
      final c=Console();
      await c.d.bind();
      var foreground=true;
      c.afterGrantWrite=(){
        if (reason=='rebind') c.d.token=null;
        if (reason=='newer') c.permit='!other-stop-marker';
        if (reason=='interrupted') throw StateError('lost write acknowledgement');
        if (reason=='background') foreground=false;
      };
      await expectLater(c.play.enable(current:() async=>foreground),failure('interrupted'));
      expect(c.permit,reason=='newer'?'!other-stop-marker':isNull);
      expect(await c.play.enabled(),isFalse);
      expect(c.actions,['status']);
    });
  }

  test('read grants cannot launch games, wrong generation and daily caps block start',() async {
    final c=Console();
    await c.d.bind();
    expect((await c.play.start()).available,isFalse);
    expect(c.actions,isEmpty);
    expect(c.d.reads,2);
    c.phase='disabled';
    expect((await c.enable()).enabled,isFalse);
    expect(c.permit,isNull);
    c.phase='ready';
    final first=await c.enable();
    c.sequence++;
    await c.play.start(expectedEpoch:first.epoch);
    c.used=2;
    await c.play.start();
    c.limit=0;
    await c.play.start();
    expect(c.actions, isNot(contains('start')));
    c.limit=-1;
    expect((await c.play.status()).available,isTrue);
    await c.d.link.disconnect();
    await c.d.bind();
    expect(await c.play.enabled(),isFalse);
    await c.play.start();
    expect(c.actions,isNot(contains('start')));
    expect(c.d.factReads,isEmpty);
  });

  test('disarming during binding lookup after the status response prevents dispatch',() async {
    final c=Console();
    final v=await c.enable();
    c.actions.clear();
    c.disarmAfterStatus=true;
    final result=await c.play.start(expectedEpoch:v.epoch);
    expect(c.permit,isNull);
    expect(c.actions,['status']);
    expect(result.busy,isTrue);
  });

  test('an unknown receipt prevents another game and a late acceptance is paused',() async {
    final c=Console();
    final v=await c.enable();
    c.cancel=true;
    final stale=await c.play.start(expectedEpoch:v.epoch);
    expect(stale.busy,isTrue);
    expect(c.actions.sublist(c.actions.length-2),['start','pause']);
    expect(stale.progressed,isFalse);
    expect(ValleyPlayState.decode({'version':1,'phase':'completed'},'').busy,isTrue);
  });

  test('post-dispatch resume checks still pause the original task on lost permission or ownership',() async {
    for (final disarm in [true,false]) {
      final c=Console();
      const task='bbccaabb-11aa-42bb-8610-123456780000';
      c.phase='paused';
      c.task=task;
      final grant=await c.enable();
      c.actions.clear();
      c.cancel=disarm;
      final result=await c.play.resume(grant.epoch,() async=>true,afterDispatch:() async=>disarm);
      expect(result.status,'unknown');
      expect(c.actions,['status','start','pause']);
      expect(c.task,task);
    }
  });

  test('disarm immediately, keep exclusion until a terminal receipt, never retry start',() async {
    final c=Console();
    final v=await c.enable();
    final started=await c.play.start(expectedEpoch:v.epoch);
    expect(started.accepted,isTrue);
    expect(started.progressed,isFalse);
    c.phase='running';
    await c.play.disable();
    expect(c.releases,1);
    expect(await c.play.enabled(),isFalse);
    expect((await c.play.status()).busy,isTrue);
    await c.play.start();
    c.phase='paused';
    expect((await c.play.status()).status,'off');
    expect(c.actions.where((s)=>s=='start'),hasLength(1));
    expect(c.actions,contains('pause'));
    expect(c.permit,isNull);
  });

  test('can disconnect after revocation and can stop during a provider update',() async {
    final c=Console();
    await c.enable();
    await c.play.start();
    c.d.override=() async=>{'version':1,'status':'updating'};
    expect((await c.play.pause()).status,'unknown');
    expect(c.releases,1);
    expect(await c.play.enabled(),isTrue);
    c.d.override=() async=>{'version':1,'status':'disabled'};
    expect((await c.play.disable()).busy,isFalse);
    expect(c.releases,2);
    expect(c.permit,isNull);
    expect((await c.play.status()).status,'off');
  });

  testWidgets('screen confirmation toggles consent and never launches a game',(tester) async {
    final c=Console();
    await c.d.bind();
    await tester.pumpWidget(MaterialApp(home:ValleyLinkPage(link:c.d.link,play:c.play)));
    await tester.pumpAndSettle();
    Future<void> tap(String label) async {
      final at=find.text(label);
      await tester.ensureVisible(at);
      await tester.pumpAndSettle();
      await tester.tap(at);
      await tester.pumpAndSettle();
    }
    await tap('允许自主游玩');
    await tap('取消');
    expect(c.actions,isEmpty);
    await tap('允许自主游玩');
    await tap('确认允许');
    expect(c.permit,isNotNull);
    expect(find.textContaining('已用 0 / 2'),findsOneWidget);
    c.reason='notifications';
    await tap('刷新进度');
    expect(find.textContaining('山谷的系统通知'),findsOneWidget);
    expect(find.text('续玩这一天'),findsNothing);
    await tap('关闭自主游玩');
    expect(c.permit,isNull);
    expect(c.actions, everyElement('status'));
    expect(tester.takeException(),isNull);
  });
}
