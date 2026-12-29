import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

import '../../core/storage/message_attachment_storage.dart';

/// Detail cards alone may use an original. A restored item's dimensions can
/// describe the original even while the readable preview is only 256 px.
class AlbumDetailPreview extends StatelessWidget {
  const AlbumDetailPreview({
    super.key,
    required this.thumbnail,
    required this.original,
    required this.revision,
    required this.fileFor,
    required this.missing,
  });

  final String thumbnail;
  final String? original;
  final Object revision;
  final Future<File> Function(String) fileFor;
  final Widget missing;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final edge = constraints.biggest.longestSide * MediaQuery.devicePixelRatioOf(context);
      final pixels = edge.clamp(1, MessageAttachmentStorage.thumbnailLongestEdge).ceil();
      return _DetailFrame(
        key: ValueKey((thumbnail, original, revision, pixels)),
        source: this,
        pixels: pixels,
      );
    },
  );
}

// FileImage alone keys on the path. Legacy restores can reuse the same path.
class _RevisionImage extends FileImage {
  const _RevisionImage(super.file, this.revision);
  final Object revision;

  @override
  bool operator ==(Object other) => other is _RevisionImage &&
      file.path == other.file.path && revision == other.revision;

  @override
  int get hashCode => Object.hash(file.path, revision);
}

class _DetailFrame extends StatefulWidget {
  const _DetailFrame({required super.key, required this.source, required this.pixels});
  final AlbumDetailPreview source;
  final int pixels;

  @override
  State<_DetailFrame> createState() => _DetailFrameState();
}

typedef _Candidate = ({ImageProvider image, int edge});

class _DetailFrameState extends State<_DetailFrame> {
  // Keep the selection stable across comments/tag edits. A new binding or DPR
  // replaces this state and can't receive the old async selection.
  late final thumbnail = _read(widget.source.thumbnail);
  late final original = _read(widget.source.original);
  late final selection = _select();

  Future<_Candidate?> _read(String? path) async {
    if (path == null || path.isEmpty) return null;
    final source = widget.source;
    final pixels = widget.pixels;
    try {
      final file = await source.fileFor(path);
      final stat = await file.stat();
      if (!mounted || stat.type != FileSystemEntityType.file || stat.size == 0) return null;
      final buffer = await ui.ImmutableBuffer.fromFilePath(file.path);
      ui.ImageDescriptor? descriptor;
      try {
        descriptor = await ui.ImageDescriptor.encoded(buffer);
        final edge = descriptor.width > descriptor.height ? descriptor.width : descriptor.height;
        final revision = (source.revision, stat.size, stat.modified, stat.changed);
        return (
          image: ResizeImage(
            _RevisionImage(file, revision),
            width: pixels,
            height: pixels,
            policy: ResizeImagePolicy.fit,
          ),
          edge: edge,
        );
      } finally {
        descriptor?.dispose();
        buffer.dispose();
      }
    } catch (_) {
      return null;
    }
  }

  Future<({bool preferOriginal, bool canRetry})> _select() async {
    final small = await thumbnail;
    if (!mounted || widget.source.original == null ||
        widget.source.thumbnail == widget.source.original) {
      return (preferOriginal: false, canRetry: false);
    }
    if (small == null) return (preferOriginal: true, canRetry: false);
    if (small.edge >= widget.pixels) return (preferOriginal: false, canRetry: true);
    final full = await original;
    return (preferOriginal: full != null && full.edge > small.edge, canRetry: full != null);
  }

  static const _loading = ColoredBox(color: Color(0x191F2937));

  Widget _show(bool useOriginal, bool canRetry) {
    Widget fallback() => canRetry ? _show(!useOriginal, false) : widget.source.missing;
    return FutureBuilder<_Candidate?>(
      future: useOriginal ? original : thumbnail,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) return _loading;
        final candidate = snapshot.data;
        if (candidate == null) return fallback();
        return Image(
          image: candidate.image,
          fit: BoxFit.contain,
          // A readable header doesn't guarantee the first frame can decode.
          errorBuilder: (_, __, ___) => fallback(),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: selection,
    builder: (context, snapshot) {
      final choice = snapshot.data;
      if (choice == null) return _loading;
      return _show(choice.preferOriginal, choice.canRetry);
    },
  );
}
