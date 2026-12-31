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
    await db.insert('consent', {'slot': 1, 'token': value},
        conflictAlgorithm: ConflictAlgorithm.replace);
    try {
      if (await token() == value && await current()) return;
    } catch (_) {
      // Roll back this grant only, even if the platform vanished mid-write.
    }
    await db.delete('consent', where: 'token = ?', whereArgs: [value]);
    throw const FishingFailure('interrupted');
  }

  Future<void> disable() async {
    await (await _database).delete('consent');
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
    if (previous.isNotEmpty && previous.single['phase'] != 'returned') return false;
    final sameWake = previous.isNotEmpty && previous.single['wake'] == wake;
    if (seq != (sameWake ? (previous.single['seq'] as int) + 1 : 1)) return false;
    if ((await tx.query('steps', where: 'request = ? OR step = ?',
        whereArgs: [request, step], limit: 1)).isNotEmpty) return false;
    await tx.insert('steps', {'session': session, 'request': request, 'step': step,
        'wake': wake, 'seq': seq, 'phase': 'reserved'});
    return true;
  });

  Future<bool> transition(String token, String session, String request, String from, String to) async =>
      await (await _database).update('steps', {'phase': to},
          where: 'request = ? AND phase = ? AND EXISTS '
            '(SELECT 1 FROM consent WHERE token = ? AND session = ?)',
          whereArgs: [request, from, token, session]) == 1;
}
