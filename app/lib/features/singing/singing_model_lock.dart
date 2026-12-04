import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

/// The sibling lock file must survive model removal. Unlinking it would let a
/// new caller lock a different inode while contenders still hold the old one.
Future<T> withSingingModelLock<T>(
  Directory root,
  Future<T> Function() action,
) async {
  await root.parent.create(recursive: true);
  final file = File('${root.path}.lock');
  final handle = await file.open(mode: FileMode.append);
  try {
    if (Platform.isWindows) {
      await handle.lock(FileLock.blockingExclusive);
    } else {
      await _acquirePosixLock(handle, file.path);
    }
    return await action();
  } finally {
    await handle.close();
  }
}

final _flock = DynamicLibrary.process()
    .lookupFunction<Int32 Function(Int32, Int32), int Function(int, int)>(
      'flock',
    );

Future<void> _acquirePosixLock(RandomAccessFile handle, String path) async {
  // POSIX SCM_RIGHTS encodes native int file descriptors. Encoding this one
  // Dart-owned handle borrows its fd without opening a socket or duplicating
  // it. The VM owns cleanup if the engine exits before the finally block runs.
  final message = SocketControlMessage.fromHandles([
    ResourceHandle.fromFile(handle),
  ]);
  final bytes = message.data;
  if (bytes.length != sizeOf<Int>()) {
    throw FileSystemException('无法取得歌声模型的本机锁', path);
  }
  final fd = ByteData.sublistView(bytes).getInt32(0, Endian.host);
  // Unlike POSIX File.lock (fcntl), flock excludes independently opened
  // handles even across isolates/engines in the same Android process.
  const exclusive = 2, nonblocking = 4;
  final deadline = Stopwatch()..start();
  while (_flock(fd, exclusive | nonblocking) != 0) {
    if (deadline.elapsed >= const Duration(minutes: 2)) {
      throw FileSystemException('歌声模型仍在使用或无法加锁，请稍后重试', path);
    }
    await Future<void>.delayed(const Duration(milliseconds: 75));
  }
}
