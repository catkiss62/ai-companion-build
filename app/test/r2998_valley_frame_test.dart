import 'dart:convert';
import 'dart:typed_data';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/valley/valley_fishing.dart';
import 'package:ai_companion_localfirst/core/valley/valley_vision.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:uuid/uuid.dart';

import 'r2996_valley_views_test.dart' show ViewDevice;
import 'valley_fishing_test.dart' show Device, factRow, failure, original;

class ShareFrameDevice {
  final device = Device();
  late final ViewDevice view = ViewDevice(device);
  final now = DateTime.now().millisecondsSinceEpoch;
  String grant = const Uuid().v4();
  late final Database storage;
  late final ValleyVision vision;
  late final ValleyVisionSession session;
  late final ValleyReplayBook book;
  late final String digest;
  late final List<FishingRow> entries;
  final sent = <String>[];
  final override = <String,Object?>{};
  bool noAnswer = false;
  bool active = true;

  FishingRow _entry(String kind, List<String> phases) {
    final stamp = {'day':2,'time':1800,'source':const Uuid().v4(),'savedAt':now-1000};
    return {
      ...stamp,'event':const Uuid().v4(),'kind':kind,'location':kind=='farm'?'农场':'矿区',
      'expiresAt':now + const Duration(hours:36).inMilliseconds,
      'frames':<FishingRow>[
        for (final p in phases) {
          ...stamp,'digest':digest,'phase':p,'generatedAt':now,
          if (p=='before') ...{
            'time':1600,'source':const Uuid().v4(),
            'savedAt':now - const Duration(hours:24).inMilliseconds,
          },
        }
      ],
    };
  }

  Future<FishingRow?> _fetch(String method, String? key) async {
    if (!method.startsWith('replay')) return view.fetch(method,key);
    final scope = {...view.access,'version':5,'replayGrant':grant};
    if (method=='replayList') return {...scope,'entries':jsonEncode(entries)};
    final parts = key!.split('/');
    final item = entries.singleWhere((e)=>e['event']==parts.first);
    Uint8List? png;
    if (method=='replayView') {
      sent.add(key);
      png = (await view.fetch('savedView','map'))!['png'] as Uint8List;
    }
    return {
      ...scope,'entry':jsonEncode(item),'index':int.parse(parts.last),
      'digest':digest,'width':2,'height':2,if (png!=null) 'png':png,...override,
    };
  }

  Future<void> init(AppDatabase db) async {
    storage = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath,
        options:OpenDatabaseOptions(singleInstance:false));
    device.row = {...original, 'savedAt':now, 'eventSavedAt':now-2000};
    device.factOverride = (topic) async => {...factRow(topic), 'savedAt':now};
    await device.bind();
    view.access['savedAt'] = now;
    digest = (await view.fetch('savedView','map'))!['digest'] as String;
    entries = [_entry('watch',['start','middle']),_entry('farm',['before','after']),_entry('sign',[])];
    vision = ValleyVision(db,link:device.link,storage:storage,fetch:_fetch,
        describe:({required png,required question,required evidence,required current,required requestId}) async {
          if (noAnswer) return null;
          return view.describe(png:png,question:question,evidence:evidence,current:current,requestId:requestId);
        });
    await vision.enable(await vision.access(),() async => true);
    session = await vision.session(() async => active);
    await session.enableReplay();
    book = await session.replays();
  }

  Future<void> close() => storage.close();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late ShareFrameDevice d;
  Future<bool> yes() async => true;

  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    d = ShareFrameDevice();
    await d.init(db);
  });
  tearDown(() async { await d.close(); await db.closeForTesting(); });

  test('R29.9.8 selected image and recognition use the same immutable episode and phase',() async {
    final watch = d.book.episodes.first;
    final frame = await d.book.shareFrame(watch,2,requestId:'one',focus:'看看这里');
    expect(d.sent, ['${watch.event}/1']);
    expect(frame.evidence,contains('远观'));
    expect(frame.evidence,contains('中段'));
    expect(d.view.descriptions.single,frame.evidence);
    expect(frame.description,'左上有一片蓝色');
    expect(frame.digest,d.digest);
    expect(sha256.convert(frame.png).toString(),frame.digest);
    expect(() => frame.png[0]=0, throwsA(isA<UnsupportedError>()));
    await expectLater(d.book.shareFrame(watch,2,requestId:'one',focus:'看看这里'),failure('missing_replay'));
    expect(d.view.requests,1);
    expect(await d.session.current(inTransaction:true),isTrue);
    d.override['digest'] = '0'*64;
    expect(await d.session.current(inTransaction:true),isFalse);
  });

  test('24 hours gates both event and source frame even when a redraw is new',() async {
    DateTime at(int t) => DateTime.fromMillisecondsSinceEpoch(t);
    final watch = d.book.episodes.first;
    final farm = d.book.episodes[1];
    final sign = d.book.episodes.last;
    final end = watch.savedAt + const Duration(hours:24).inMilliseconds;
    expect(watch.shareableFrame(1,at(end-1)),isTrue);
    expect(watch.shareableFrame(1,at(end)),isFalse);
    expect(watch.shareableFrame(1,at(d.now-1)),isFalse);
    expect(watch.shareableFrame(1,at(watch.savedAt-1)),isFalse);
    expect(farm.shareableFrame(1,at(d.now)),isFalse);
    expect(farm.shareableFrame(2,at(d.now)),isTrue);
    expect(farm.frameSavedAt(1),lessThan(farm.frameSavedAt(2)));
    expect(sign.shareableFrame(1,at(d.now)),isFalse);
    for (final index in [-1,0,1,3]) {
      await expectLater(d.book.shareFrame(farm,index,requestId:'old',focus:''),failure('missing_replay'));
    }
    expect(d.sent,isEmpty);
    expect(d.view.requests,0);
    // The voluntary 72-hour replay still permits the old before-frame.
    expect(await d.book.look(farm,1,requestId:'asked',focus:''),contains('上次保存'));
    d.entries.first['expiresAt']=d.now + const Duration(minutes:5).inMilliseconds;
    final updated = (await (await d.vision.session(yes)).replays()).episodes.first;
    expect(updated.shareableFrame(1,at(updated.expiresAt-1)),isTrue);
    expect(updated.shareableFrame(1,at(updated.expiresAt)),isFalse);
  });

  test('share authority survives new saves but revocation invalidates queued pictures',() async {
    final previous = d.book.shareAuthority;
    d.view.access['revision']=const Uuid().v4();
    d.entries.removeLast();
    final fresh = await d.vision.session(yes);
    final book = await fresh.replays();
    expect(book.shareAuthority,previous);
    expect(await d.session.current(inTransaction:true),isFalse);
    await expectLater(book.shareFrame(d.book.episodes.first,1,requestId:'wrong',focus:''),failure('missing_replay'));
    expect(d.sent,isEmpty);
    await d.vision.disableReplay();
    final again = await d.vision.session(yes);
    await again.enableReplay();
    expect((await again.replays()).shareAuthority,isNot(previous));
    expect(await fresh.current(inTransaction:true),isFalse);
  });

  test('missing or late recognition does not produce a usable attachment',() async {
    final watch = d.book.episodes.first;
    d.noAnswer = true;
    await expectLater(d.book.shareFrame(watch,1,requestId:'empty',focus:''),failure('missing_replay'));
    d.noAnswer = false;
    d.view.during = () async { d.grant = const Uuid().v4(); };
    await expectLater(d.book.shareFrame(watch,1,requestId:'late',focus:''),failure('changed'));
    expect(d.view.requests,1);
    expect(await d.session.current(inTransaction:true),isFalse);
  });

  test('tampered PNG is rejected before calling the model',() async {
    d.override['png'] = Uint8List(300);
    await expectLater(d.book.shareFrame(d.book.episodes.first,1,requestId:'bad',focus:''),failure('invalid'));
    expect(d.view.requests,0);
  });
}
