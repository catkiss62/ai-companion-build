import 'dart:convert';
import 'package:ai_companion_localfirst/core/sync/snapshot_archive_limits.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const limits = SnapshotArchiveLimits();

  test('capacity boundaries accept exact maxima without allocating large files', () {
    limits.validateArchiveBytes(limits.maxArchiveBytes);
    limits.validatePayload(
      stateBytes: limits.maxStateBytes,
      manifestBytes: limits.maxManifestBytes,
      bundledFileBytes: limits.maxBundledFileBytes,
      expandedBytes: limits.maxStateBytes + limits.maxManifestBytes +
          limits.maxBundledFileBytes,
      entryCount: limits.maxArchiveEntries,
    );
  });

  test('ZIP capacity rejects an empty or one-byte-oversized archive', () {
    for (final bytes in [0, -1, limits.maxArchiveBytes + 1]) {
      expect(() => limits.validateArchiveBytes(bytes), throwsFormatException);
    }
  });

  test('state, manifest, bundled bytes and entry limits fail closed', () {
    for (final values in [
      [limits.maxStateBytes + 1, 1, 0, 2],
      [1, limits.maxManifestBytes + 1, 0, 2],
      [1, 1, limits.maxBundledFileBytes + 1, 2],
      [1, 1, 0, limits.maxArchiveEntries + 1],
      [0, 1, 0, 2],
      [1, 0, 0, 2],
    ]) {
      expect(() => limits.validatePayload(
        stateBytes: values[0],
        manifestBytes: values[1],
        bundledFileBytes: values[2],
        expandedBytes: values[0] + values[1] + values[2],
        entryCount: values[3],
      ), throwsFormatException);
    }
  });

  test('expanded bytes must include the entire payload and fit its own bound', () {
    for (final expanded in [1, limits.maxExpandedBytes + 1]) {
      expect(() => limits.validatePayload(
        stateBytes: 1, manifestBytes: 1, bundledFileBytes: 0,
        expandedBytes: expanded, entryCount: 2,
      ), throwsFormatException);
    }
  });
  test('audit8 content-addressed manifest size under nominal limits',(){
    const limits=SnapshotArchiveLimits();
    for(final count in [3000,3400]){
      final files=<String,String>{};
      for(var i=0;i<count;i++){
        final a=(i*2).toRadixString(16).padLeft(64,'0');
        final b=(i*2+1).toRadixString(16).padLeft(64,'0');
        files['originals/$a.jpg']=a;
        files['thumbnails/$b.png']=b;
      }
      final manifest=utf8.encode(const JsonEncoder.withIndent('  ').convert({'media_files':files})).length;
      final media=count*128*1024;
      var allowed=true;
      try{
        limits.validatePayload(stateBytes:10485760,manifestBytes:manifest,bundledFileBytes:media,
          expandedBytes:10485760+manifest+media,entryCount:2+files.length);
      }on FormatException {allowed=false;}
      print('AUD8 manifest count=$count minBytes=$manifest allowed=$allowed');
    }
  });

}
