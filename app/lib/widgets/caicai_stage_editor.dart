import 'package:flutter/material.dart';
import 'caicai_live2d_stage.dart';

/// Lives over the chat stage. Preview is transactional; cancel restores the snapshot.
class CaicaiStageEditor extends StatefulWidget {
  const CaicaiStageEditor({super.key, required this.mode, required this.initial});
  final String mode;
  final Map<Object?, Object?> initial;
  @override
  State<CaicaiStageEditor> createState() => _CaicaiStageEditorState();
}
class _CaicaiStageEditorState extends State<CaicaiStageEditor> {
  late double _scale, _x, _y;
  Rect _head = Rect.zero;
  bool _readingHead = false;
  Future<bool>? _lastHeadPreview;
  double _startScale = 1;
  Offset _start = Offset.zero, _origin = Offset.zero;
  Rect _startHead = Rect.zero;
  bool _resizeHead = false, _saving = false;
  String? _error;
  late final String _profile;
  late final int? _profileGeneration;
  late final Map<String, Object?>? _editorIdentity;
  bool get _ownsEditor => _profile == CaicaiLive2DService.activeProfile &&
      _profileGeneration == CaicaiLive2DService.profileGeneration &&
      identical(_editorIdentity, CaicaiLive2DService.editor.value);
  @override
  void initState() {
    super.initState();
    _profile = CaicaiLive2DService.activeProfile;
    _profileGeneration = CaicaiLive2DService.profileGeneration;
    _editorIdentity = CaicaiLive2DService.editor.value;
    _scale = (widget.initial['scale'] as num?)?.toDouble() ?? 1;
    _x = (widget.initial['x'] as num?)?.toDouble() ?? 0;
    _y = (widget.initial['y'] as num?)?.toDouble() ?? 0;
    if (widget.mode == 'head') {
      _head = _readRect(widget.initial['headRect']) ?? Rect.zero;
      if (_head.isEmpty) {
        WidgetsBinding.instance.addPostFrameCallback((_) => _loadHead());
      }
    }
  }

  Rect? _readRect(Object? value) {
    if (value is! List || value.length != 4 ||
        !value.every((v) => v is num && v.isFinite)) return null;
    final rect = Rect.fromLTRB((value[0] as num).toDouble(), (value[1] as num).toDouble(),
      (value[2] as num).toDouble(), (value[3] as num).toDouble());
    return rect.isEmpty ? null : rect;
  }

  // The settings route may still cover the model when beginEdit runs.
  // Never display a fabricated rectangle or save it over calibration.
  Future<void> _loadHead() async {
    if (!mounted || !_ownsEditor || _readingHead || _saving) return;
    setState(() { _readingHead = true; _error = null; });
    for (var i = 0; i < 24; i++) {
      if (!mounted || !_ownsEditor || _saving) return;
      try {
        final rect = _readRect(await CaicaiLive2DService.command('readHeadBox'));
        if (!mounted || !_ownsEditor || _saving) return;
        if (rect != null) {
          setState(() { _head = rect; _readingHead = false; });
          return;
        }
      } catch (_) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    if (mounted && _ownsEditor && !_saving) {
      setState(() { _readingHead = false; _error = '还没读到摸头区域，请等立绘显示后重试'; });
    }
  }
  Future<bool> _preview(String command, Object value) async {
    if (!_ownsEditor) return false;
    try {
      final state = await CaicaiLive2DService.command(command, value);
      return state is Map;
    } catch (e) {
      if (mounted && _ownsEditor) setState(() => _error = '预览失败：$e');
      return false;
    }
  }
  Future<void> _finish(bool save) async {
    if (!_ownsEditor) return;
    setState(() => _saving = true);
    try {
      // Commit only an accepted preview. Replaying its old coordinates here
      // could overwrite an intervening native settings restore.
      final preview = _lastHeadPreview;
      if (save && preview != null) {
        final accepted = await preview;
        if (!mounted || !_ownsEditor) return;
        if (!accepted) throw StateError('立绘还未就绪，请重新拖动摸头区域');
      }
      final done = await CaicaiLive2DService.command('finishEdit', save);
      if (done != true) throw StateError('调校已中断，请重新打开');
      if (_ownsEditor) CaicaiLive2DService.editor.value = null;
    } catch (e) { if (mounted) setState(() { _saving = false; _error = '保存失败：$e'; }); }
  }
  @override
  Widget build(BuildContext context) => PopScope(
    canPop: false,
    onPopInvokedWithResult: (didPop, result) { if (!didPop && !_saving) _finish(false); },
    child: LayoutBuilder(builder: (context, box) {
    final size = box.biggest;
    final headMode = widget.mode == 'head';
    final waiting = headMode && _head.isEmpty;
    final rect = Rect.fromLTRB(_head.left*size.width, _head.top*size.height,
      _head.right*size.width, _head.bottom*size.height);
    return Stack(fit: StackFit.expand, children: [
      GestureDetector(
        behavior: HitTestBehavior.opaque,
        onScaleStart: _saving || waiting ? null : (d) {
          _start = d.localFocalPoint; _origin = Offset(_x,_y); _startScale = _scale; _startHead = _head;
          _resizeHead = (d.localFocalPoint-rect.bottomRight).distance < 56;
        },
        onScaleUpdate: _saving || waiting ? null : (d) {
          final delta = d.localFocalPoint-_start;
          setState(() {
            if (headMode) {
              if (_resizeHead) {
                _head = Rect.fromLTRB(_startHead.left,_startHead.top,
                  (_startHead.right+delta.dx/size.width).clamp(_startHead.left+.06, _startHead.left+1.5).toDouble(),
                  (_startHead.bottom+delta.dy/size.height).clamp(_startHead.top+.06, _startHead.top+1.5).toDouble());
              } else if (d.pointerCount > 1) {
                _head = Rect.fromCenter(center: _startHead.center,
                  width: (_startHead.width*d.scale).clamp(.06,1.5).toDouble(), height: (_startHead.height*d.scale).clamp(.06,1.5).toDouble());
              } else {
                _head = _startHead.shift(Offset(delta.dx/size.width,delta.dy/size.height));
              }
              _error = null;
              _lastHeadPreview = _preview('previewHeadBox', [_head.left,_head.top,_head.right,_head.bottom]);
            } else {
              _scale = (_startScale*d.scale).clamp(.35,6).toDouble();
              final focal = Offset(_start.dx*2/size.width-1,1-_start.dy*2/size.height);
              _x = focal.dx-(focal.dx-_origin.dx)*_scale/_startScale+2*delta.dx/size.width;
              _y = focal.dy-(focal.dy-_origin.dy)*_scale/_startScale-2*delta.dy/size.height;
              _preview('previewStage', {'scale':_scale,'x':_x,'y':_y});
            }
          });
        },
        child: headMode && !waiting ? CustomPaint(painter: _HeadBoxPainter(rect)) : const SizedBox.expand(),
      ),
      Positioned(left: 12, right: 12, bottom: 16, child: Card(child: Padding(
        padding: const EdgeInsets.all(12), child: Column(mainAxisSize: MainAxisSize.min, children: [
          if (waiting && _error == null) const Text('正在读取摸头区域…')
          else if (!waiting) Text(headMode ? '摸头区域：拖动框，双指或拖右下角缩放' : '拖动调整位置，双指缩放'),
          if (_error != null) Text(_error!),
          Row(mainAxisAlignment: MainAxisAlignment.end, children: [
            TextButton(onPressed: _saving ? null : () => _finish(false), child: const Text('取消')),
            if (waiting && _error != null)
              TextButton(onPressed: _saving ? null : _loadHead, child: const Text('重试')),
            FilledButton(onPressed: _saving || waiting ? null : () => _finish(true), child: const Text('确认')),
          ]),
        ]),
      ))),
    ]);
  }));
}
class _HeadBoxPainter extends CustomPainter {
  const _HeadBoxPainter(this.rect);
  final Rect rect;
  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(rect, Paint()..color=Colors.pinkAccent.withValues(alpha:.16));
    canvas.drawRect(rect, Paint()..color=Colors.pinkAccent..style=PaintingStyle.stroke..strokeWidth=3);
    canvas.drawCircle(rect.bottomRight, 12, Paint()..color=Colors.pinkAccent);
  }
  @override
  bool shouldRepaint(_HeadBoxPainter old) => old.rect != rect;
}
