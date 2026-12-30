import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

import '../../core/storage/message_attachment_storage.dart';

/// A restored item's dimensions can describe the original even while its
/// readable preview is only 256 px. Inspect the file actually being shown.
class AlbumDetailPreview extends StatelessWidget {
  const AlbumDetailPreview({
    super.key,
    required this.thumbnail,
    required this.original,
    required this.revision,
    required this.fileFor,
    required this.missing,
  }) : _grid = false;

  const AlbumDetailPreview.grid({
    super.key,
    required this.thumbnail,
    required this.original,
    required this.revision,
    required this.fileFor,
    required this.missing,
  }) : _grid = true;

  final bool _grid;
  final String thumbnail;
  final String? original;
  final Object revision;
  final Future<File> Function(String) fileFor;
  final Widget missing;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final edge = constraints.biggest.longestSide * MediaQuery.devicePixelRatioOf(context);
      final pixels = edge.clamp(1, _grid ? 512 : MessageAttachmentStorage.thumbnailLongestEdge).ceil();
      return _DetailFrame(
        key: ValueKey((_grid, thumbnail, original, revision, pixels)),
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
        final longest = math.max(descriptor.width, descriptor.height);
        final shortest = math.min(descriptor.width, descriptor.height);
        // Detail contains the entire image. A square grid tile crops it, so
        // the SHORT side must cover the tile. Bound panoramas on both axes.
        const limit = MessageAttachmentStorage.thumbnailLongestEdge;
        final target = source._grid
            ? math.min(limit, (pixels * longest / shortest).ceil())
            : pixels;
        final edge = source._grid
            ? math.min(shortest, (shortest * limit / longest).round())
            : longest;
        final revision = (source.revision, stat.size, stat.modified, stat.changed);
        return (
          image: ResizeImage(
            _RevisionImage(file, revision),
            width: target,
            height: target,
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

  // Limit both file probes and first-frame decodes. Remove tiles scrolled
  // away before their turn. Never queue any work for off-screen album pages.
  static int _active = 0;
  static final _waiting = <Completer<bool>>{};
  Completer<bool>? _ticket;
  late final _gridImage = _loadGrid();

  @override
  void dispose() {
    final ticket = _ticket;
    if (ticket != null && _waiting.remove(ticket)) ticket.complete(false);
    super.dispose();
  }

  Future<_Candidate?> _loadGrid() async {
    if (_active >= 2) {
      final ticket = Completer<bool>();
      _ticket = ticket;
      _waiting.add(ticket);
      if (!await ticket.future) return null;
    } else {
      _active++;
    }
    try {
      if (!mounted) return null;
      final choice = await selection;
      if (!mounted) return null;
      for (final useOriginal in [
        choice.preferOriginal,
        if (choice.canRetry) !choice.preferOriginal,
      ]) {
        final candidate = await (useOriginal ? original : thumbnail);
        if (!mounted) return null;
        if (candidate == null) continue;
        // Share Flutter's existing image cache with the Image below. A
        // readable header can still be followed by a damaged first frame.
        var failed = false;
        await precacheImage(candidate.image, context, onError: (_, __) => failed = true);
        if (!mounted) return null;
        if (!failed) return candidate;
      }
      return null;
    } finally {
      if (_waiting.isEmpty) {
        _active--;
      } else {
        final next = _waiting.first;
        _waiting.remove(next);
        next.complete(true);
      }
    }
  }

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
  Widget build(BuildContext context) {
    if (widget.source._grid) {
      return FutureBuilder<_Candidate?>(
        future: _gridImage,
        builder: (_, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) return _loading;
          final candidate = snapshot.data;
          if (candidate == null) return widget.source.missing;
          return Image(
            image: candidate.image,
            fit: BoxFit.cover,
            errorBuilder: (_, __, ___) => widget.source.missing,
          );
        },
      );
    }
    return FutureBuilder(
      future: selection,
      builder: (context, snapshot) {
        final choice = snapshot.data;
        if (choice == null) return _loading;
        return _show(choice.preferOriginal, choice.canRetry);
      },
    );
  }
}
