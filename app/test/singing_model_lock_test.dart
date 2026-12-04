import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'model lock excludes competing stores and survives engine and process death',
    () async {
      final probe = await Process.run('dart', [
        '--packages=.dart_tool/package_config.json',
        'tools/singing/model_lock_probe.dart',
      ]);
      expect(probe.exitCode, 0, reason: '${probe.stdout}\n${probe.stderr}');
    },
    timeout: const Timeout(Duration(seconds: 60)),
    skip: Platform.isWindows,
  );
}
