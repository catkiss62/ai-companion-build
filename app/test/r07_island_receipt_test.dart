import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/policy/island_policy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fishbowl_dsh_chat_test.dart' show IslandFixture;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const rejected = {'ok': false, 'state': 'refused'};
  late IslandFixture f;
  late int epoch;
  setUp(() async {
    f = IslandFixture();
    await f.open();
    epoch = (await f.store.profile('me', at: f.now))['epoch'] as int;
  });

  Future<String?> reserve(String ref) => f.service.dshReserve(
    'me',
    epoch,
    'batch',
    const IslandVerdict(payload: {}, write: true),
    path: 'isle/act',
    ref: ref,
  );

  Future<String> phase() async {
    final db = await f.store.db;
    return (await db.query('island_dsh_effects')).single['phase'] as String;
  }

  for (final code in ['timeout', 'unknown', 'unavailable', 'duplicate']) {
    test('a rejected part and $code keep the reservation even with a refused summary', () async {
      expect(await reserve('attempt1'), isNull);
      await f.service.dshSettle('me', epoch, 'batch', outcome: 'refused', receipt: {
        'ok': false,
        'receipts': [
          rejected,
          {'ok': false, 'code': code},
        ],
      });
      expect(await phase(), 'pending');
      expect(await reserve('attempt2'), startsWith('重复提交'));
      await f.service.dshSettle('me', epoch, 'batch', outcome: 'refused', receipt: {
        'ok': false,
        'receipts': [rejected, rejected],
      });
      expect(await phase(), 'refused');
      expect(await reserve('attempt3'), isNull);
    });
  }

  test('the wire reports a mixed timeout as pending and a changed ref does not send twice', () async {
    f.host.actRefs.addAll(['attempt1', 'attempt2']);
    f.host.answers.add({
      'ok': true,
      'receipts': [
        rejected,
        {'ok': false, 'code': 'timeout'},
      ],
    });
    Future<Map> invoke() => f.service.dshInvoke(
      'n',
      'fishbowl_isle_act',
      {'world': {'do': 'walk', 'to': '书店'}},
      messageId: 'owner1',
      effectId: 'batch',
      cancelled: () async => false,
    );
    final result = await invoke();
    expect(result['stage'], '待核对', reason: result.toString());
    expect(result['status'], 'pending');
    expect(await phase(), 'pending');
    expect((await invoke())['submitted'], isFalse);
    expect(f.host.sent, hasLength(1));
  });

  test('a settled sibling still prevents a retry of the whole batch', () async {
    expect(await reserve('attempt1'), isNull);
    await f.service.dshSettle('me', epoch, 'batch', outcome: 'pending', receipt: {
      'receipts': [
        rejected,
        {'ok': true, 'state': 'done', 'receipt_id': 'settled'},
      ],
    });
    expect(await phase(), 'confirmed');
    expect(await reserve('attempt2'), startsWith('重复提交'));
  });
}
