import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import '../database/brain_work_fence.dart';
import 'creative_autonomy_policy.dart';
import 'creative_contract.dart';
import 'creative_release.dart';
import 'creative_workspace.dart';

/// One upgrade only. Never infer consent from the age or position of a draft.
/// The snapshot identities cover request, source and production checkpoint.
class CreativeMigrationV589 {
  const CreativeMigrationV589({
    this.archive = _archive,
    this.retire = _retire,
    this.preview = _preview,
  });

  static const marker = 'creative_migration_v589_v1';
  final Set<String> archive, retire, preview;

  static String fingerprint(Map w) => CreativeContract.hash(
    jsonEncode([
      w['id'],
      w['request_id'],
      w['current'],
      w['draft'],
      w['updated'],
      w['agent_step'],
      w['model_turns'],
    ]),
  );

  Future<bool> run(
    Database db,
    DateTime at, {
    required Future<void> Function() cleanup,
  }) async {
    if (await BrainWorkFence.value(db, marker) == 'done') return true;
    final state = await db.transaction((txn) async {
      if (!await BrainWorkFence.workAllowed(txn)) return '';
      final existing = await BrainWorkFence.value(txn, marker);
      if (existing.isNotEmpty) return existing;
      final rows = await txn.query(
        'settings',
        columns: ['key', 'value'],
        where: 'key GLOB ?',
        whereArgs: ['${CreativeContract.metaPrefix}*'],
      );
      final receipts = await txn.query(
        'settings',
        columns: ['value'],
        where: 'key GLOB ?',
        whereArgs: ['${CreativeContract.receiptPrefix}*'],
      );
      final delivered = {
        for (final row in receipts)
          CreativeContract.decode(row['value'] as String?)['work_id'],
      };
      var deleted = false;
      for (final row in rows) {
        final w = CreativeContract.decode(row['value'] as String?);
        final id = w['id'];
        if (id is! String ||
            id.isEmpty ||
            row['key'] != '${CreativeContract.metaPrefix}$id' ||
            !CreativeAutonomyPolicy.autonomous(w))
          continue;
        final shared = w['shared_at'];
        if (w['visibility'] == 'shared' &&
            shared is int &&
            CreativeRelease.target(w).isEmpty &&
            CreativeRelease.day(DateTime.fromMillisecondsSinceEpoch(shared)) ==
                CreativeRelease.day(at)) {
          await CreativeRelease.put(
            txn,
            CreativeRelease.ordinaryDayKey,
            CreativeRelease.day(at),
          );
        }
        if (w['visibility'] != 'private' ||
            w['preempt'] == 'self_retired' ||
            (w['message_id'] ?? '') != '' ||
            (w['completion_message_id'] ?? '') != '' ||
            shared != null ||
            delivered.contains(id) ||
            (w['target_day'] ?? '') != '')
          continue;
        final key = row['key'] as String;
        final hash = fingerprint(w);
        if (archive.contains(hash) && CreativeRelease.privateReady(w)) {
          if (await CreativeRelease.validSource(txn, w)) {
            await CreativeRelease.put(
              txn,
              key,
              jsonEncode(CreativeRelease.shelve(w, at)),
            );
          }
          continue;
        }
        if (w['status'] != 'paused' ||
            w['preempt'] != 'import' ||
            (w['current'] ?? '') != '' ||
            w['versions'] is! List ||
            (w['versions'] as List).isNotEmpty ||
            !(retire.contains(hash) || preview.contains(hash)))
          continue;
        final extra = [
          '${CreativeContract.playPrefix}$id',
          '${CreativeContract.playTracePrefix}$id',
          '${CreativeContract.noticePrefix}$id',
        ];
        if ((await txn.query(
          'settings',
          columns: ['key'],
          where: "key IN (?,?,?) AND value <> ''",
          whereArgs: extra,
          limit: 1,
        )).isNotEmpty)
          continue;
        if (preview.contains(hash)) {
          await CreativeRelease.put(
            txn,
            key,
            jsonEncode({
              ...w,
              'recheck_v589': true,
              'recheck_identity_v589': CreativeContract.hash(
                jsonEncode([id, w['request_id'], w['draft']]),
              ),
            }),
          );
          continue;
        }
        final workspace = CreativeWorkspace.key(id);
        final agent = CreativeContract.decode(
          await BrainWorkFence.value(txn, workspace),
        );
        if (agent.isNotEmpty && agent['request_id'] != w['request_id'])
          continue;
        await CreativeRelease.put(
          txn,
          key,
          jsonEncode({
            'schema': 1,
            'id': id,
            'status': 'deleted',
            'request_id': w['request_id'],
            'message_id': w['message_id'],
            'updated': at.millisecondsSinceEpoch,
          }),
        );
        await txn.delete(
          'settings',
          where: 'key IN (?,?,?,?)',
          whereArgs: [...extra, workspace],
        );
        deleted = true;
      }
      final next = deleted ? 'cleanup' : 'done';
      await CreativeRelease.put(txn, marker, next);
      return next;
    });
    if (state != 'cleanup') return state == 'done';
    // The normal collector re-checks all versions, illustration owners and
    // playable copies. A crash here can retry collection without rerunning edits.
    await cleanup();
    return db.transaction((txn) async {
      if (!await BrainWorkFence.workAllowed(txn)) return false;
      if (await BrainWorkFence.value(txn, marker) == 'cleanup') {
        await CreativeRelease.put(txn, marker, 'done');
      }
      return await BrainWorkFence.value(txn, marker) == 'done';
    });
  }

  static const _archive = <String>{
    '180af71ad3aa5a210cf40eeb028edb736a58c8ec96e8cc609e3fb2aa73e5851b',
    '21f10f12f6fd09b24fbba5fbba052098aa0e8ea60951ede52b84f3c872b22ec2',
    '229c379e41460e0c6bcca04bf284587ed0c97cbd06c0d2a11861823c7a6e45ed',
    '2bebd014affeede249da7c8590e64f42599450358671fd767c2241ab9e6e6e51',
    '4bb9a5a3a034b17c83bb4f81bd675e6b0e0e0bf14f770e96db95565c9de4cd59',
    '60b51981b81b6685e390d1bc530ea2fe74d3c29d20fbdae07d0c340d8d2d1673',
    '6b30e1bf0cd50d8bb16ba7104151a96a02763ea251c9c1b995958a928dea8972',
    '72186d9407c6791f738c7a52d8d9af466bdc07c54406d3fb78cb944405f61cd4',
    '7f61b05793aa59122595c46d6b483196f331aa996642fb8329712c60b2e2e6b9',
    'b1c7a9126e9c5dfcf37352ce0ff8bdaf09be26f7a36a37cf9416b18f0e9ebaaa',
    'bdc7e99a5b9177a9aaeb1fda9f508c494c752d6cd65cf2c3d59f4eadc68e197f',
    'fdc014e5a7ecf5cb9ef0152734e9f42f873b717b7d5fe443020979fb4a795e9c',
  };
  static const _retire = <String>{
    '0560b1169903ed3376950ac3b730207d5c3dcaa3654267a9c60ce0bab75d4f3e',
    '296c6aaad58e983a5c4ea0c56161378994ecae28ba010d77b4b20fd0b4245a5f',
    '343b8132ffa7a02b2196a15e92c442edfbeb932e8b6c25ee7594b521fa7ad43e',
    '80be8a5ecb939e4ecc4c0f3fd9aa10b25083def4c23886720288ea175eeb675d',
    '871da2a9c3f760b203b42bc2b51c3e27ae82726156fe9aaf324621767bcf0e4b',
    'a3cf8241854d106f82f129e321272ae60c40cd1665b58124d56ad7bc2cd89081',
    'a576ba1e47708e5252814b642cc0db8eeb57ae701069a82f5b4c79f034cf0eaf',
    'acb37721fe2fa762d5faa2461058436346daf39b40d41ab8d9ce852a8b67820d',
    'b15024dff2187d4db37ddbf8d7e4677d6b5067f77cf9ff95a7bb45d28f164598',
    'b853ef17bbb3a347eed542351a25bc57e268c3c6579ed62b2e0cb8f3493f8c73',
    'bec1947775ff33d65af217222f9b529eef905f0b22dae72ef7cf342746f713a9',
    'c1d039df94723000c00e3642f79ce214a37c2d61cd524e6362026833976270a5',
    'eeb86d60c2caa8631e9836ae7b458791f1f6e55ae137bd9b5c6e4140adadb7be',
    'ff44f6fd413ee423ebe9e123757c87dd04a159ff88c585459de8b1390291826c',
  };
  static const _preview = <String>{
    '371c1a9c50c44fd62a664fac304bbcc1b78ef476f6b61af6e43d199ff9508781',
    'c0cfa8541ab3be02471b74a624a9845126718bed94c8e4b8d01413b0d6153fa9',
  };
}
