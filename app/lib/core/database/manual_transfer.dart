part of 'app_database.dart';

// This phase belongs to the installation, never to the receiving device.
const _outboundPhase = 'manual_outbound_phase_v1';
typedef InterruptedExport = ({
  String snapshotId, String owner, String phase, int generation,
});

Future<Map<String, String>> _transferFields(DatabaseExecutor txn) async {
  const keys = [
    'active_brain', 'state_generation', 'transfer_lock', 'transfer_lock_owner',
    'pending_outbound_snapshot_id', 'pending_outbound_generation', _outboundPhase,
    'pending_import_snapshot_id', 'snapshot_recovery_pending_v1',
  ];
  final rows = await txn.query('settings', columns: const ['key', 'value'],
      where: "key IN (${List.filled(keys.length, '?').join(',')})", whereArgs: keys);
  return {for (final row in rows) row['key'] as String: row['value'] as String? ?? ''};
}

bool _hasPending(Map<String, String> fields, String key) =>
    (fields[key] ?? '').isNotEmpty;

bool _standbySource(Map<String, String> fields) =>
    fields['active_brain'] == '0' && fields['transfer_lock'] != '1' &&
    (fields[_outboundPhase] == 'delivered' || !_hasPending(fields, _outboundPhase));

InterruptedExport? _interruptedExport(Map<String, String> fields, String process) {
  final id = fields['pending_outbound_snapshot_id'] ?? '';
  final phase = fields[_outboundPhase] ?? '';
  final owner = fields['transfer_lock_owner'] ?? '';
  if (id.isEmpty || _standbySource(fields) ||
      _hasPending(fields, 'snapshot_recovery_pending_v1') ||
      _hasPending(fields, 'pending_import_snapshot_id')) return null;
  // Old releases recorded the id but no owner. Never let a second screen
  // take over a live save dialog, including one on another Flutter engine.
  if (owner.isNotEmpty) {
    final token = RegExp(r'^(.+):manual_export:([a-zA-Z0-9-]+)$').firstMatch(owner);
    if (token == null || (phase != 'unknown' &&
        (token[1] == process || process.startsWith('dart-')))) return null;
  }
  return (snapshotId: id, owner: owner, phase: phase,
      generation: int.tryParse(fields['state_generation'] ?? '') ?? 0);
}

extension ManualTransferState on AppDatabase {
  Future<({bool standby, InterruptedExport? interrupted, bool pendingImport})>
      transferPageState() async {
    final process = await _leaseOwnerEpoch();
    final fields = await _transferFields(await database);
    return (standby: fields['active_brain'] == '0',
        interrupted: _interruptedExport(fields, process),
        pendingImport: _hasPending(fields, 'pending_import_snapshot_id'));
  }

  Future<void> enterLocalStandby() async {
    final db = await database;
    await db.transaction((txn) async {
      final fields = await _transferFields(txn);
      if (fields['transfer_lock'] == '1' ||
          _hasPending(fields, 'pending_outbound_snapshot_id') ||
          _hasPending(fields, 'snapshot_recovery_pending_v1')) {
        throw StateError('请先在“备份与恢复”完成当前转移。');
      }
      await _writeControlledSetting(txn, 'active_brain', '0');
    });
  }

  // The transition is persisted before calling Android. A missing callback
  // could mean the document was completely written.
  Future<bool> markManualExportSaving(String token, String id) =>
      _advanceManualExport(token, id, 'preparing', 'saving');

  Future<bool> markManualExportUnknown(String token, String id) =>
      _advanceManualExport(token, id, 'saving', 'unknown');

  Future<bool> _advanceManualExport(String token, String id, String from, String to) {
    if (id.isEmpty || !token.contains(':manual_export:')) return Future.value(false);
    return setSettingsAtomically({_outboundPhase: to}, expectedSettings: {
      'transfer_lock': '1', 'transfer_lock_owner': token,
      'pending_outbound_snapshot_id': id, _outboundPhase: from,
    });
  }

  // Only an explicit decision can resolve a possibly delivered document.
  // Compare all fields again inside the transaction after the dialog.
  Future<void> resolveInterruptedExport(InterruptedExport expected,
      {required bool stayOnThisDevice}) async {
    final process = await _leaseOwnerEpoch();
    final db = await database;
    await db.transaction((txn) async {
      final fields = await _transferFields(txn);
      if (_interruptedExport(fields, process) != expected) {
        throw StateError('本机转移状态已变化，请重新查看。');
      }
      for (final entry in {
        'transfer_lock': '0', 'transfer_lock_owner': '',
        'active_brain': stayOnThisDevice ? '1' : '0',
        _outboundPhase: stayOnThisDevice ? '' : 'delivered',
        if (stayOnThisDevice) ...{
          'state_generation': '${expected.generation + 1}',
          'pending_outbound_snapshot_id': '', 'pending_outbound_generation': '0',
        },
      }.entries) {
        await _writeControlledSetting(txn, entry.key, entry.value);
      }
    });
  }
}
