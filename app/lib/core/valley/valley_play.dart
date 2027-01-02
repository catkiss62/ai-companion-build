import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../database/app_database.dart';
import 'valley_fishing.dart';

typedef PlayCommand = Future<FishingRow?> Function(Map<String,Object> command);

class ValleyPlayState {
  const ValleyPlayState(this.status, {this.task='', this.epoch='', this.sequence=0,
    this.reason='', this.enabled=false, this.blocked=false, this.progressed=false,
    this.calls=0, this.minutes=0, this.limit=2, this.used=0, this.day=0, this.date='',
    this.accepted=false});

  final String status, task, epoch, reason, date;
  final int sequence, calls, minutes, limit, used, day;
  final bool enabled, blocked, progressed, accepted;
  bool get completed => status=='completed';
  bool get handedOff => status=='failed' && reason=='player_saved' && progressed;
  bool get busy => status=='unknown' || status=='running' || status=='starting';
  bool get exhausted => limit==0 || (limit>0 && used>=limit && !(status=='paused' && progressed));
  bool get available => enabled && !blocked && !exhausted && (status=='ready' || completed);
  bool get resumable => enabled && !blocked && !exhausted && status=='paused';

  static final _uuid=RegExp(r'^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$');
  static const unknown=ValleyPlayState('unknown',blocked:true);
  static const off=ValleyPlayState('off');
  static ValleyPlayState decode(FishingRow? row, String permit) {
    if (row==null || row['version']!=1) return unknown;
    final phase=row['phase'], code=row['reason'];
    if (phase is! String || code is! String || !RegExp(r'^[a-zA-Z0-9_-]{0,64}$').hasMatch(code)) return unknown;
    if (phase=='disabled' && row['enabled']==false) return ValleyPlayState('disabled',reason:code);
    if (row['enabled']!=true || row['blocked'] is! bool || row['progress'] is! bool ||
        !const {'starting','running','completed','failed','paused','ready','unknown'}.contains(phase)) return unknown;
    final task=row['task'], date=row['date'];
    if (task is! String || !(phase=='ready' && task.isEmpty || _uuid.hasMatch(task)) ||
        date is! String || !RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(date)) return unknown;
    for (final key in ['day','sequence','limit','used','minutes','calls']) {
      final n=row[key];
      if (n is! int || n < (key=='limit' ? -1 : 0) || n>9007199254740991) return unknown;
    }
    final seq=row['sequence'] as int, minutes=row['minutes'] as int;
    final progress=row['progress']==true;
    if (progress!=(minutes>0) || (phase=='completed' && !progress)) return unknown;
    // Only a verified save at the handoff certifies the autonomous portion.
    // A generic player stop, interruption or later manual save proves nothing.
    final handedOff = code=='player_saved';
    if (handedOff && (phase!='failed' || !progress || minutes>1440 ||
        row['blocked']!=true || row['accepted']==true)) return unknown;
    return ValleyPlayState(phase,reason:code,task:task,sequence:seq,epoch:'$permit.$seq',
      enabled:true,blocked:row['blocked']==true,accepted:row['accepted']==true,day:row['day'] as int,
      date:date,minutes:minutes,calls:row['calls'] as int,limit:row['limit'] as int,used:row['used'] as int,
      progressed:progress && (phase=='completed' || phase=='paused' || handedOff));
  }
}

/// A separate explicit device switch, bound to the random local read-grant
/// epoch. Never export this switch, a command or a service response to chat.
class ValleyPlay {
  ValleyPlay._(this.link,this._read,this._write,this._send,{this.release});
  ValleyPlay.inject(ValleyFishingLink link, Future<String?> Function() read,
      Future<void> Function(String?) write, PlayCommand send,{Future<void> Function()? release})
      : this._(link,read,(value,[valid]) async {
          if (valid!=null && !await valid()) return false;
          await write(value);
          return true;
        },send,release:release);
  final Future<void> Function()? release;
  static Future<void> releaseLocal() async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<bool>('releaseValleyPlay').timeout(const Duration(seconds:2));
    } catch (_) { /* Loss of the native connection also expires the lease. */ }
  }
  final ValleyFishingLink link;
  final Future<String?> Function() _read;
  final Future<bool> Function(String?,[Future<bool> Function()? valid]) _write;
  final PlayCommand _send;
  static const _channel=MethodChannel('cn.littlewhale.companion/valley');
  factory ValleyPlay(AppDatabase db) {
    Future<File> file() async => File((await getApplicationSupportDirectory()).path+'/valley-play-v1');
    return ValleyPlay._(ValleyFishingLink.local(db),() async {
      if (!Platform.isAndroid) return null;
      final f=await file();
      if (!await f.exists()) return null;
      if (await f.length()>128) return null;
      return f.readAsString();
    },(value,[valid]) async {
      final f=await file();
      if (value==null) {
        if (await f.exists()) {
          if (valid!=null && !await valid()) return false;
          await f.delete();
        }
        return true;
      }
      final tmp=File(f.path+'.'+const Uuid().v4());
      try {
        await tmp.writeAsString(value,flush:true);
        // Staging and flushing can outlive the consent screen. Recheck
        // the owner before the atomic rename exposes a live permit.
        if (valid!=null && !await valid()) return false;
        await tmp.rename(f.path);
        return true;
      } finally {
        if (await tmp.exists()) await tmp.delete();
      }
    },(command)=>_channel.invokeMapMethod<String,Object?>('playValley',command),release:releaseLocal);
  }

  Future<String?> _permit() async {
    final p=await _read();
    if (p==null) return null;
    final parts=p.split('.');
    if (parts.length!=2 || !ValleyPlayState._uuid.hasMatch(parts.last) ||
        parts.first!=await link.bindingEpoch()) return null;
    // Binding lookup yields to the UI. A disarm during that lookup wins.
    return await _read()==p ? p : null;
  }
  Future<bool> enabled() async {
    try { return await _permit()!=null; } catch (_) { return false; }
  }
  Future<ValleyPlayState> _command(Map<String,String> identity, String permit,
      String action, String task, int sequence) async {
    final row=await _send({...identity,'action':action,'task':task,'sequence':sequence})
        .timeout(const Duration(seconds:8));
    final result=ValleyPlayState.decode(row,permit);
    if (result.accepted && (action!='start' || task!=result.task ||
        sequence!=result.sequence || result.status!='starting')) return ValleyPlayState.unknown;
    return result;
  }

  /// Only called by the settings screen, following the user's confirmation.
  Future<ValleyPlayState> enable({required Future<bool> Function() current}) async {
    final epoch=await link.bindingEpoch();
    if (epoch==null) throw const FishingFailure('unbound');
    final previous=await _read();
    Future<bool> valid() async => epoch==await link.bindingEpoch() && await current();
    final identity=await link.playIdentity(valid);
    final p=epoch+'.'+const Uuid().v4();
    final state=await _command(identity,p,'status','',0);
    if (!state.enabled || state.status=='unknown' || state.status=='failed') return state;
    try {
      if (await _write(p,() async => await _read()==previous && await valid()) &&
          await _permit()==p && await current()) return state;
    } catch (_) {
      // An interrupted publish may have committed. Remove only our nonce.
    }
    await _write(null,() async => await _read()==p);
    throw const FishingFailure('interrupted');
  }

  Future<ValleyPlayState> status() async {
    try {
      final marker=await _read();
      if (marker==null) return ValleyPlayState.off;
      if (!marker.startsWith('!')) return _run('status');
      // An acknowledged stop is not yet a pause. Only lift the game mutex
      // when the remote has stopped or this binding no longer exists.
      final epoch=await link.bindingEpoch();
      if (epoch==null || !marker.startsWith('!'+epoch+'.')) return ValleyPlayState.off;
      final id=await link.playIdentity(() async=>await _read()==marker);
      final state=await _command(id,marker,'status','',0);
      if (state.busy) return ValleyPlayState.unknown;
      await _write(null,() async => await _read()==marker);
      return ValleyPlayState.off;
    } on FishingFailure catch (e) {
      if (const {'unbound','changed','disabled','not_installed','unsupported_version'}.contains(e.code)) {
        return ValleyPlayState.off;
      }
      return ValleyPlayState.unknown;
    } catch (_) { return ValleyPlayState.unknown; }
  }
  Future<ValleyPlayState> start({Future<bool> Function()? current,String? expectedEpoch}) =>
      _run('start',current:current,expectedEpoch:expectedEpoch);
  Future<ValleyPlayState> resume(String epoch,Future<bool> Function() current,
          {Future<bool> Function()? afterDispatch}) =>
      _run('resume', expectedEpoch:epoch, current:current, afterDispatch:afterDispatch);
  Future<ValleyPlayState> pause() async {
    // The status provider may itself be busy committing a save. Signal the
    // held connection before looking up that save, even during a disk race.
    await release?.call();
    return _run('pause');
  }

  // Disarm even when the remote is unavailable. Stop an already accepted
  // request by exact task ID. Do not treat a pause request as a receipt.
  Future<ValleyPlayState> disable() async {
    final previous=await _read();
    if (previous==null) return ValleyPlayState.off;
    final marker=previous.startsWith('!') ? previous : '!'+previous;
    try {
      await _write(marker);
    } finally {
      await release?.call();
    }
    try {
      final epoch=await link.bindingEpoch();
      if (epoch==null || !marker.startsWith('!'+epoch+'.')) return ValleyPlayState.off;
      final identity=await link.playIdentity(() async=>await _read()==marker);
      final state=await _command(identity,marker,'status','',0);
      if (state.busy && state.task.isNotEmpty && await _read()==marker) {
        await _command(identity,marker,'pause',state.task,state.sequence);
      }
      if (state.busy) return ValleyPlayState.unknown;
      await _write(null,() async => await _read()==marker);
      return ValleyPlayState.off;
    } on FishingFailure catch (e) {
      if (const {'unbound','changed','disabled','not_installed','unsupported_version'}.contains(e.code)) {
        await _write(null,() async => await _read()==marker);
        return ValleyPlayState.off;
      }
      return ValleyPlayState.unknown;
    } catch (_) { return ValleyPlayState.unknown; }
  }

  Future<ValleyPlayState> _run(String op,{Future<bool> Function()? current,
      Future<bool> Function()? afterDispatch, String? expectedEpoch}) async {
    try {
      final p=await _permit();
      if (p==null) return ValleyPlayState.off;
      Future<bool> validFor(Future<bool> Function()? check) async =>
          (check==null || await check()) && p==await _permit();
      Future<bool> valid() => validFor(current);
      final id=await link.playIdentity(valid);
      final view=await _command(id,p,'status','',0);
      if (!await valid()) return ValleyPlayState.unknown;
      if (op=='status' || !view.enabled || op=='pause' && (!view.busy || view.task.isEmpty)) return view;
      if (expectedEpoch!=null && view.epoch!=expectedEpoch) return ValleyPlayState.unknown;
      if (op=='start' && !view.available || op=='resume' && !view.resumable) return view;
      final task=op=='start' ? const Uuid().v4() : view.task;
      final result=await _command(id,p,op=='pause'?'pause':'start',task,view.sequence);
      // Only a screen-specific condition may be retired after dispatch.
      // Re-read the same local grant even if the engine is now in the background.
      if (!await validFor(afterDispatch ?? current)) {
        if (result.accepted) await _command(id,p,'pause',task,result.sequence);
        return ValleyPlayState.unknown;
      }
      return result;
    } on FishingFailure catch (e) {
      if (const {'unbound','changed','disabled','not_installed','unsupported_version'}.contains(e.code)) {
        return const ValleyPlayState('disabled',blocked:true);
      }
      return ValleyPlayState.unknown;
    } catch (_) { return ValleyPlayState.unknown; }
  }
}
