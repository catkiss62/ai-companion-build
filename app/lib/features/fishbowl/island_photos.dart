import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import '../../core/fishbowl/island_client.dart';
import '../../core/fishbowl/island_photo_library.dart';
import '../../core/fishbowl/island_service.dart';
import '../../core/platform/android_bridge.dart';
import 'island_songs.dart';

/// Called only by an explicit save. The existing Android gallery bridge
/// needs a path, so keep a private staging file only until it returns.
Future<bool> saveIslandOriginal(Uint8List bytes, Future<bool> Function() current) async {
  Directory? temp;
  try {
    final mime = IslandPhotoLibrary.mime(bytes);
    if (!await current()) return false;
    temp = await (await getTemporaryDirectory()).createTemp('island-export-');
    final source = await File('${temp.path}/original').writeAsBytes(bytes);
    if (!await current()) return false;
    return await AndroidBridge.instance.saveImageToGallery(
      sourcePath: source.path, suggestedName: '鱼缸岛', mimeType: mime,
      stillCurrent: current,
    );
  } catch (_) {
    return false;
  } finally {
    try {
      await temp?.delete(recursive: true);
    } on FileSystemException {
      // The OS can also reclaim files in the private temporary directory.
    }
  }
}

class IslandPhotosPage extends StatefulWidget {
  const IslandPhotosPage({super.key, required this.load});
  final Future<IslandOnlineAlbum> Function() load;

  @override
  State<IslandPhotosPage> createState() => _IslandPhotosPageState();
}

class _IslandPhotosPageState extends State<IslandPhotosPage> with WidgetsBindingObserver {
  IslandOnlineAlbum? _album;
  String? _error;
  Timer? _watch;
  bool _checking = false;
  bool _expanding = false;
  bool _songs = false;
  bool _expanded = false;
  Key _gridKey = UniqueKey();
  int? _index;
  PageController? _pages;
  bool _zoomed = false;
  final _queue = _ThumbQueue();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _load();
  }

  Future<void> _load() async {
    _watch?.cancel();
    setState(() {
      _album = null;
      _expanded = false;
      _gridKey = UniqueKey();
      _error = null;
    });
    try {
      final result = await widget.load();
      if (!mounted) return;
      setState(() => _album = result);
      _watch = Timer.periodic(const Duration(seconds: 5), (_) => _check());
    } catch (e) {
      if (mounted) setState(() => _error = e is IslandError ? e.message : '暂时无法打开岛上相册');
    }
  }

  Future<void> _more() async {
    final shown = _album;
    final fetch = shown?.loadMore;
    if (_expanding || fetch == null || shown == null) return;
    setState(() => _expanding = true);
    try {
      final next = await fetch();
      if (!mounted || _album != shown) return;
      if (!await next.current()) {
        if (mounted && _album == shown) _invalidate();
        return;
      }
      if (!mounted || _album != shown) return;
      setState(() {
        _album = next;
        _expanded = true;
      });
    } catch (e) {
      if (!mounted || _album != shown) return;
      await _check();
      if (!mounted || _album != shown) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(e is IslandError ? e.message : '暂时无法读取更早的记录，请稍后再试。'),
      ));
    } finally {
      if (mounted) setState(() => _expanding = false);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _check();
  }

  Future<void> _check() async {
    final album = _album;
    if (album == null || _checking) return;
    _checking = true;
    try {
      if (await album.current()) return;
    } catch (_) {
      // Hide the previous account's pictures if its ownership is uncertain.
    } finally {
      _checking = false;
    }
    if (!mounted || album != _album) return;
    _invalidate();
  }

  void _invalidate() {
    _watch?.cancel();
    _closeViewer();
    setState(() {
      _album = null;
      _error = '岛上账号或同步状态已变化，请重新打开相册。';
    });
  }

  void _closeViewer() {
    _pages?.dispose();
    _pages = null;
    setState(() {
      _index = null;
      _zoomed = false;
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _watch?.cancel();
    _pages?.dispose();
    super.dispose();
  }

  Widget _songList(IslandOnlineAlbum album) {
    if (album.songs.isEmpty) return const Center(child: Text('当前列表中没有歌曲'));
    return ListView.builder(
      itemCount: album.songs.length,
      itemBuilder: (context, index) {
        final song = album.songs[index];
        return ListTile(
          leading: const Icon(Icons.music_note_outlined),
          title: Text(song.title, maxLines: 2, overflow: TextOverflow.ellipsis),
          trailing: const Icon(Icons.play_circle_outline),
          onTap: _expanding ? null : () => showDialog<void>(
            context: context,
            builder: (_) => IslandSongPlayer(
              title: song.title, load: song.load, current: album.current,
            ),
          ),
        );
      },
    );
  }

  Widget _tabs(IslandOnlineAlbum album) {
    final canExpand = album.loadMore != null;
    final hint = album.atLimit
        ? '本次最多查看最近 ${IslandClient.albumWindows.last} 条媒体记录'
        : !canExpand && _expanded
            ? '已显示岛服本次返回的可见记录'
            : _songs ? '点播时加载音频' : '点开查看原图';
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 6),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        SegmentedButton<bool>(
          showSelectedIcon: false,
          segments: [
            ButtonSegment(value: false, label: Text('照片 ${album.photos.length}')),
            ButtonSegment(value: true, label: Text('歌曲 ${album.songs.length}')),
          ],
          selected: {_songs},
          onSelectionChanged: (values) => setState(() => _songs = values.single),
        ),
        ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 44),
          child: Row(children: [
            Expanded(child: Text(hint, style: Theme.of(context).textTheme.bodySmall)),
            if (canExpand)
              TextButton(
                onPressed: _expanding ? null : _more,
                child: Text(_expanding ? '正在读取…' : '查看更早'),
              ),
          ]),
        ),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    final album = _album;
    final index = _index;
    final viewing = index != null && album != null;
    return PopScope<void>(
      canPop: !viewing,
      onPopInvokedWithResult: (popped, _) {
        if (!popped && viewing) _closeViewer();
      },
      child: Scaffold(
        appBar: AppBar(
          leading: viewing ? BackButton(onPressed: _closeViewer) : null,
          title: Text(viewing ? '${index + 1} / ${album.photos.length}' : '岛上相册'),
          actions: [
            if (!viewing && (album != null || _error != null))
              IconButton(tooltip: '刷新相册', onPressed: _expanding ? null : _load, icon: const Icon(Icons.refresh)),
          ],
        ),
        body: SafeArea(
          child: Stack(fit: StackFit.expand, children: [
            if (album == null)
              Center(child: Padding(
                padding: const EdgeInsets.all(24),
                child: _error != null ? Text(_error!) : const CircularProgressIndicator(),
              ))
            else
              Offstage(
                offstage: viewing,
                child: Column(children: [
                  _tabs(album),
                  if (_songs)
                    Expanded(child: _songList(album))
                  else if (album.photos.isEmpty)
                    const Expanded(child: Center(child: Text('当前列表中没有照片或绘画')))
                  else
                    Expanded(child: GridView.builder(
                      key: _gridKey,
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      cacheExtent: 0,
                      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: 3, crossAxisSpacing: 6, mainAxisSpacing: 6,
                      ),
                      itemCount: album.photos.length,
                      itemBuilder: (context, i) {
                        final photo = album.photos[i];
                        return Semantics(
                          key: ObjectKey(photo),
                          button: true, label: photo.caption,
                          child: GestureDetector(
                            onTap: _expanding ? null : () => setState(() {
                              _pages = PageController(initialPage: i);
                              _index = i;
                            }),
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(12),
                              child: ColoredBox(
                                color: Theme.of(context).colorScheme.surfaceContainerHighest,
                                child: Stack(fit: StackFit.expand, children: [
                                  _Picture(album: album, photo: photo, queue: _queue),
                                  if (photo.painting)
                                    const Positioned(right: 6, bottom: 6, child: Icon(
                                      Icons.palette_outlined, size: 18, color: Colors.white,
                                      shadows: [Shadow(blurRadius: 4)],
                                    )),
                                ]),
                              ),
                            ),
                          ),
                        );
                      },
                    )),
                ]),
              ),
            if (viewing)
              PageView.builder(
                controller: _pages,
                physics: _zoomed ? const NeverScrollableScrollPhysics() : null,
                onPageChanged: (i) => setState(() {
                  _index = i;
                  _zoomed = false;
                }),
                itemCount: album.photos.length,
                itemBuilder: (context, i) => i == index
                    ? _Picture(
                        key: ObjectKey(album.photos[i]),
                        album: album, photo: album.photos[i],
                        zoom: (zoomed) {
                          if (_index == i && _zoomed != zoomed) {
                            setState(() => _zoomed = zoomed);
                          }
                        },
                      )
                    : const SizedBox.shrink(),
              ),
          ]),
        ),
      ),
    );
  }
}

// Three independent lanes keep rapid scrolling from opening an unbounded
// number of connections. Disposed tiles skip their turn before any IO.
class _ThumbQueue {
  final _lanes = List<Future<void>>.generate(3, (_) => Future<void>.value());
  int _next = 0;
  void add(Future<void> Function() load) {
    final i = _next++ % _lanes.length;
    _lanes[i] = _lanes[i].then((_) => load());
  }
}

class _Picture extends StatefulWidget {
  const _Picture({super.key, required this.album, required this.photo, this.queue, this.zoom});
  final IslandOnlineAlbum album;
  final IslandOnlinePhoto photo;
  final _ThumbQueue? queue;
  final ValueChanged<bool>? zoom;
  @override
  State<_Picture> createState() => _PictureState();
}

class _PictureState extends State<_Picture> {
  ui.Image? _image;
  Uint8List? _original;
  String? _error;
  bool _saving = false;
  final _transform = TransformationController();
  bool get _thumb => widget.queue != null;

  @override
  void initState() {
    super.initState();
    if (_thumb) {
      widget.queue!.add(_load);
    } else {
      _transform.addListener(_zoom);
      _load();
    }
  }

  void _zoom() => widget.zoom?.call(_transform.value.getMaxScaleOnAxis() > 1.001);

  Future<void> _load() async {
    if (!mounted) return;
    try {
      final bytes = await (_thumb ? widget.photo.thumbnail() : widget.photo.original());
      if (!mounted) return;
      final image = await _decode(bytes, _thumb ? 400 : 2560);
      if (!mounted) {
        image.dispose();
        return;
      }
      setState(() {
        _image = image;
        if (!_thumb) _original = bytes;
      });
    } catch (e) {
      if (mounted) setState(() => _error = e is IslandError ? e.message : '暂时无法显示这张图片');
    }
  }

  // Bypass Flutter's global ImageCache. Decode only a bounded display copy;
  // manual export uses the original bytes, including their original format.
  static Future<ui.Image> _decode(Uint8List bytes, int edge) async {
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    try {
      final descriptor = await ui.ImageDescriptor.encoded(buffer);
      try {
        final w = descriptor.width, h = descriptor.height;
        if (w <= 0 || h <= 0 || w * h > 64000000) {
          throw const IslandError('照片尺寸超出可显示范围');
        }
        final codec = await descriptor.instantiateCodec(
          targetWidth: w >= h && w > edge ? edge : null,
          targetHeight: h > w && h > edge ? edge : null,
        );
        try {
          return (await codec.getNextFrame()).image;
        } finally {
          codec.dispose();
        }
      } finally {
        descriptor.dispose();
      }
    } finally {
      buffer.dispose();
    }
  }

  Future<void> _save() async {
    final bytes = _original;
    if (_saving || bytes == null) return;
    setState(() => _saving = true);
    final album = widget.album;
    final saved = await saveIslandOriginal(bytes, () async =>
        mounted && await album.current() && mounted);
    if (!mounted) return;
    setState(() => _saving = false);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(saved ? '已保存到手机相册' : '未能保存，请检查同步状态、相册权限和存储空间')),
    );
  }

  @override
  void dispose() {
    _transform.dispose();
    _image?.dispose();
    _original = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_error != null) {
      if (_thumb) return const Center(child: Icon(Icons.image_not_supported_outlined));
      return Center(child: Column(mainAxisSize: MainAxisSize.min, children: [
        Text(_error!),
        TextButton(onPressed: () {
          setState(() => _error = null);
          _load();
        }, child: const Text('重试')),
      ]));
    }
    if (_image == null) {
      return const Center(child: SizedBox.square(
        dimension: 24, child: CircularProgressIndicator(strokeWidth: 2),
      ));
    }
    if (_thumb) return RawImage(image: _image, fit: BoxFit.cover);
    return Column(children: [
      Expanded(child: InteractiveViewer(
        transformationController: _transform,
        panEnabled: _transform.value.getMaxScaleOnAxis() > 1.001,
        maxScale: 5,
        child: SizedBox.expand(child: RawImage(image: _image, fit: BoxFit.contain)),
      )),
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Text(widget.photo.caption, maxLines: 3, overflow: TextOverflow.ellipsis),
      ),
      TextButton.icon(
        onPressed: _saving ? null : _save,
        icon: const Icon(Icons.download_outlined),
        label: Text(_saving ? '保存中…' : '保存到手机相册'),
      ),
    ]);
  }
}
