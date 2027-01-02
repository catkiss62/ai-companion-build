import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import 'valley_fishing.dart';

String decisionHash(Object value) => sha256.convert(utf8.encode(jsonEncode(value))).toString();

/// Device-local. The foreground and background engines share one SQLite
/// gate, outside the companion's transferable database. Never cache replies,
/// prompt text, credentials or raw game identifiers here.
class ValleyDecisionGrant {
  ValleyDecisionGrant(this.link, {Database? storage}) : _storage = storage;
  final ValleyFishingLink link;
  final Database? _storage;
  late final Future<Database> _database = _open();

  Future<Database> _open() async {
    final db = _storage ?? await openDatabase(
      '${(await getApplicationSupportDirectory()).path}/valley-decision-v1.db',
    );
    await db.transaction((tx) async {
      await tx.execute('CREATE TABLE IF NOT EXISTS consent (slot INTEGER PRIMARY KEY, token TEXT, session TEXT)');
      // Empty on upgrade. Neither an old save's dialogue flag nor an existing
      // decision grant authorizes additional first-channel calls.
      await tx.execute('CREATE TABLE IF NOT EXISTS npc_consent '
          '(slot INTEGER PRIMARY KEY, owner TEXT NOT NULL, nonce TEXT NOT NULL)');
      await tx.execute('CREATE TABLE IF NOT EXISTS sessions (epoch TEXT PRIMARY KEY, owner TEXT NOT NULL)');
      await tx.execute('CREATE TABLE IF NOT EXISTS steps (number INTEGER PRIMARY KEY, '
          'request TEXT UNIQUE NOT NULL, step TEXT UNIQUE NOT NULL, session TEXT NOT NULL, '
          'wake TEXT NOT NULL, seq INTEGER NOT NULL, phase TEXT NOT NULL)');
      await tx.execute('CREATE INDEX IF NOT EXISTS by_session ON steps(session, number)');
    });
    return db;
  }

  Future<String?> token() async {
    final rows = await (await _database).query('consent', limit: 1);
    if (rows.isEmpty) return null;
    final value = rows.single['token'] as String;
    final binding = await link.bindingEpoch();
    return binding != null && value.startsWith('$binding.') && value.length == 73 ? value : null;
  }

  Future<void> enable(Future<bool> Function() current) async {
    final binding = await link.bindingEpoch();
    if (binding == null) throw const FishingFailure('unbound');
    await link.inspect(currentTurn: current);
    final db = await _database;
    if (await link.bindingEpoch() != binding || !await current()) throw const FishingFailure('changed');
    final value = '$binding.${const Uuid().v4()}';
    await db.transaction((tx) async {
      await tx.delete('npc_consent');
      await tx.insert('consent', {'slot': 1, 'token': value},
          conflictAlgorithm: ConflictAlgorithm.replace);
    });
    try {
      if (await token() == value && await current()) return;
    } catch (_) {
      // Roll back this grant only, even if the platform vanished mid-write.
    }
    await db.delete('consent', where: 'token = ?', whereArgs: [value]);
    throw const FishingFailure('interrupted');
  }

  Future<void> disable() async {
    await (await _database).transaction((tx) async {
      await tx.delete('npc_consent');
      await tx.delete('consent');
    });
  }

  static final _nonce = RegExp(r'^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$');

  /// The game sees a revocable nonce, never the local binding or decision token.
  Future<String?> npcGrantFor(String owner) async {
    final rows = await (await _database).rawQuery(
      'SELECT nonce FROM npc_consent JOIN consent ON owner = token WHERE npc_consent.slot = 1 AND owner = ?',
      [owner],
    );
    final value = rows.isEmpty ? null : rows.single['nonce'];
    return value is String && _nonce.hasMatch(value) ? value : null;
  }

  Future<bool> npcEnabled() async {
    final owner = await token();
    return owner != null && await npcGrantFor(owner) != null;
  }

  Future<void> enableNpc({required Future<bool> Function() current}) async {
    final owner = await token();
    if (owner == null) throw const FishingFailure('unbound');
    await link.inspect(currentTurn: current);
    if (!await current() || await token() != owner) throw const FishingFailure('changed');
    final db = await _database;
    final nonce = const Uuid().v4();
    // No callback or cross-app I/O inside the database write lock.
    await db.transaction((tx) async {
      if ((await tx.query('consent', where: 'token = ?', whereArgs: [owner])).isEmpty) {
        throw const FishingFailure('changed');
      }
      await tx.insert('npc_consent', {'slot':1, 'owner':owner, 'nonce':nonce},
          conflictAlgorithm: ConflictAlgorithm.replace);
    });
    try {
      if (await current() && await token() == owner && await npcGrantFor(owner) == nonce) return;
    } catch (_) {
      // A later grant must survive a stale dialog's rollback.
    }
    await db.delete('npc_consent', where: 'nonce = ?', whereArgs: [nonce]);
    throw const FishingFailure('interrupted');
  }

  Future<void> disableNpc() async {
    await (await _database).delete('npc_consent');
  }

  /// Repeated checks can validate the current owner, never revive an old
  /// session under a new grant, task, brain, or resident.
  Future<bool> admit(String token, String session, String owner, {required bool check}) async =>
      (await _database).transaction((tx) async {
        final rows = await tx.query('consent', where: 'token = ?', whereArgs: [token]);
        if (rows.isEmpty) return false;
        final seen = await tx.query('sessions', where: 'epoch = ?', whereArgs: [session]);
        if (seen.isNotEmpty) return seen.single['owner'] == owner && rows.single['session'] == session;
        if (!check) return false;
        await tx.insert('sessions', {'epoch': session, 'owner': owner});
        await tx.update('consent', {'session': session});
        return true;
      });

  /// A crash between reserving a step and returning a complete reply leaves
  /// the step uncertain. Neither engine may retry it or skip over it.
  Future<bool> reserve(String token, String session, String request, String step,
      String wake, int seq) async => (await _database).transaction((tx) async {
    if ((await tx.query('consent', where: 'token = ? AND session = ?',
        whereArgs: [token, session])).isEmpty) return false;
    final previous = await tx.query('steps', where: 'session = ?', whereArgs: [session],
        orderBy: 'number DESC', limit: 1);
    if (previous.isNotEmpty && !const {'returned', 'skipped'}.contains(previous.single['phase'])) return false;
    final sameWake = previous.isNotEmpty && previous.single['wake'] == wake;
    if (seq != (sameWake ? (previous.single['seq'] as int) + 1 : 1)) return false;
    if ((await tx.query('steps', where: 'request = ? OR step = ?',
        whereArgs: [request, step], limit: 1)).isNotEmpty) return false;
    await tx.insert('steps', {'session': session, 'request': request, 'step': step,
        'wake': wake, 'seq': seq, 'phase': 'reserved'});
    return true;
  });

  // Only a unique, still-unsent step whose NPC grant is no longer valid may
  // end locally. Never release a sent/uncertain step to bypass the sequence.
  Future<bool> skipRevokedNpc(String token, String session, String request, String nonce) async =>
      await (await _database).rawUpdate(
          "UPDATE steps SET phase = 'skipped' WHERE request = ? AND session = ? AND phase = 'reserved' "
          'AND EXISTS (SELECT 1 FROM consent WHERE token = ? AND session = ?) '
          'AND NOT EXISTS (SELECT 1 FROM npc_consent WHERE slot = 1 AND owner = ? AND nonce = ?)',
          [request, session, token, session, token, nonce]) == 1;

  Future<bool> transition(String token, String session, String request, String from, String to,
      {String? npcGrant}) async {
    const scope = ' AND EXISTS (SELECT 1 FROM npc_consent WHERE slot = 1 AND owner = ? AND nonce = ?)';
    return await (await _database).update('steps', {'phase': to},
        where: 'request = ? AND phase = ? AND session = ? AND EXISTS '
            "(SELECT 1 FROM consent WHERE token = ? AND session = ?)${npcGrant == null ? '' : scope}",
        whereArgs: [request, from, session, token, session, if (npcGrant != null) ...[token, npcGrant]]) == 1;
  }
}
