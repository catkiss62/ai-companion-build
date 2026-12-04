// Standalone Dart VM probe for the isolate-group and process lifetimes used by
// Flutter engines. It also serves as its own lock-holding child process.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:ai_companion_localfirst/features/singing/singing_model_lock.dart';

const _limit = Duration(seconds: 10);

Future<void> main(List<String> args, [SendPort? ready]) async {
  if (args.isNotEmpty) {
    await withSingingModelLock(Directory(args.single), () async {
      final keepAlive = ReceivePort();
      if (ready != null) {
        ready.send(true);
      } else {
        stdout.writeln('held');
        await stdout.flush();
      }
      await keepAlive.first;
    });
    return;
  }

  final temp = await Directory.systemTemp.createTemp('singing-model-lock-');
  final root = Directory('${temp.path}/models');
  try {
    final held = Completer<void>();
    final release = Completer<void>();
    final first = withSingingModelLock(root, () async {
      held.complete();
      await release.future;
    });
    await held.future.timeout(_limit);
    await _checkContender(root, () async {
      release.complete();
      await first;
    });

    final packages = (await Isolate.packageConfig)!;
    final started = ReceivePort(), exited = ReceivePort();
    final engine = await Isolate.spawnUri(
      Platform.script,
      [root.path],
      started.sendPort,
      packageConfig: packages,
      onExit: exited.sendPort,
    );
    try {
      await started.first.timeout(_limit);
      await _checkContender(root, () async {
        engine.kill(priority: Isolate.immediate);
        await exited.first.timeout(_limit);
      });
    } finally {
      engine.kill(priority: Isolate.immediate);
      started.close();
      exited.close();
    }

    final child = await Process.start(Platform.resolvedExecutable, [
      '--packages=${packages.toFilePath()}',
      Platform.script.toFilePath(),
      root.path,
    ]);
    try {
      await child.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .firstWhere((line) => line == 'held')
          .timeout(_limit);
      await _checkContender(root, () async {
        if (!child.kill(ProcessSignal.sigkill)) {
          throw StateError('Child exited before the crash check');
        }
        await child.exitCode.timeout(_limit);
      });
    } finally {
      child.kill(ProcessSignal.sigkill);
    }
  } finally {
    await temp.delete(recursive: true);
  }
}

Future<void> _checkContender(
  Directory root,
  Future<void> Function() release,
) async {
  var entered = false;
  final contender = withSingingModelLock(root, () async => entered = true);
  await Future<void>.delayed(const Duration(milliseconds: 250));
  final overlapped = entered;
  await release();
  await contender.timeout(_limit);
  if (overlapped) {
    throw StateError('Two independent holders entered the model directory');
  }
}
