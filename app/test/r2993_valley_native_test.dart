import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

// Source-level wiring only. Cross-UID Binder delivery and Android process loss
// still require a device with the two pinned signing identities.
void main() {
  const root = 'android/app/src/main';
  const host = '$root/kotlin/com/aicompanion/localfirst';
  String source(String name) => File('$host/$name.kt').readAsStringSync();
  final bridge = source('ValleyDecisionService');

  test('reverse decisions require their own pinned peer and permission', () {
    const permission = 'com.aicompanion.localfirst.permission.VALLEY_DECIDE';
    final manifest = File('$root/AndroidManifest.xml').readAsStringSync();
    final peer = source('ValleyFishingChannel');
    final digest = RegExp(r'private const val CERT = "([a-f0-9]{64})"')
        .firstMatch(peer)!
        .group(1)!
        .toUpperCase();
    final service = RegExp(r'<service\s[^>]*\.ValleyDecisionService"[^>]*>')
        .firstMatch(manifest)!
        .group(0)!;
    final grant = RegExp('<permission\\s[^>]*"${RegExp.escape(permission)}"[^>]*>')
        .firstMatch(manifest)!
        .group(0)!;
    expect(grant, contains('android:knownCerts="$digest"'));
    expect(grant, contains('android:protectionLevel="signature|knownSigner"'));
    expect(service, contains('android:permission="$permission"'));
    expect(service, isNot(contains('android:process')));
    for (final check in [
      permission, 'msg.sendingUid', 'checkPermission(PERMISSION',
      'getPackagesForUid(uid)?.singleOrNull()', 'info.applicationInfo?.uid',
      'info.sharedUserId', 'apkContentsSigners?.singleOrNull()',
      'ValleyFishingContract.trustedSigner',
    ]) {
      expect(bridge, contains(check));
    }
  });

  test('only a live, ready engine can own a decision and its reply', () {
    final ui = source('MainActivity');
    final service = source('OverlayBubbleService');
    for (final action in ['available(true)', 'available(false)', 'dispose()']) {
      expect(ui, contains('valleyDecision?.$action'));
    }
    expect(service, matches(RegExp(
      r'backgroundBrainReady = true\s+backgroundValleyDecision\?\.available\(true\)',
    )));
    expect('backgroundValleyDecision?.dispose()'.allMatches(service).length,
        'backgroundValleyFishing?.dispose()'.allMatches(service).length);
    for (final check in [
      'ai_companion/valley_decision', 'ready && available',
      'ValleyDecisionPolicy.select(session, brain, ui)',
      'ValleyDecisionChannel.ownerFor(p.endpoint)',
      'if (next !== p.endpoint) disconnect(cause)',
      'ValleyDecisionPolicy.stage(p.endpoint, endpoint, r.id, args)',
      'ValleyDecisionPolicy.acceptsPulse(p.pulse, stamp, now, p.leaseMs)',
      'if (what == READY) p.pulse else SystemClock.elapsedRealtime()',
      'request !== r', 'peer !== p', 'p.seen.add(id)', 'linkToDeath',
      'invokeMethod("cancel", r.id, object : MethodChannel.Result',
      'ValleyDecisionPolicy.cancelReceipt(result)', 'SystemClock.elapsedRealtime() < r.deadline',
      'invokeMethod("decide"', 'payload.size !in 1..MAX_REQUEST',
      'memory.setProtect(OsConstants.PROT_READ)',
    ]) {
      expect(bridge, contains(check));
    }
    expect(bridge, isNot(contains('ui ?: brain')));
    final policy = source('ValleyDecisionPolicy');
    expect(policy, contains('session === brain || session === ui'));
    expect(policy, contains('else brain ?: ui'));
    for (final launch in ['FlutterEngine(', 'startActivity(', 'startService(',
        'startForegroundService(', 'requestBrainWake(']) {
      expect(bridge, isNot(contains(launch)));
    }
  });
}
