import 'package:flutter/material.dart';

import '../../core/presentation/whale_motion.dart';
import '../../widgets/microphone_icon.dart';
import '../../widgets/thinking_icon.dart';

enum ComposerAction { sticker, image, singing, video, thinking }

class ChatComposerTools extends StatefulWidget {
  const ChatComposerTools({
    super.key,
    required this.availableHeight,
    required this.deepThinking,
    required this.onSelected,
    this.singingAvailable = true,
  });

  final double availableHeight;
  final bool deepThinking;
  final bool singingAvailable;
  final ValueChanged<ComposerAction> onSelected;

  @override
  State<ChatComposerTools> createState() => _ChatComposerToolsState();
}

class _ChatComposerToolsState extends State<ChatComposerTools> {
  bool _showTools = false;

  @override
  Widget build(BuildContext context) => TweenAnimationBuilder<double>(
    tween: Tween(begin: WhaleMotion.enabled(context) ? .92 : 1.0, end: 1.0),
    curve: Curves.easeOutCubic,
    duration: WhaleMotion.duration(context, 160),
    builder: (context, scale, child) => Transform.scale(
      alignment: Alignment.bottomCenter,
      scale: scale,
      child: child,
    ),
    child: Material(
      elevation: 8,
      shadowColor: const Color(0x99080612),
      color: const Color(0xff302c3c),
      shape: const StadiumBorder(side: BorderSide(color: Color(0x25e2d2ff))),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: widget.availableHeight),
        child: SingleChildScrollView(
          key: ValueKey(_showTools),
          primary: false,
          padding: const EdgeInsets.symmetric(vertical: 5),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: _showTools
                ? [
                    if (widget.singingAvailable)
                      IconButton(
                        tooltip: '唱歌',
                        onPressed: () =>
                            widget.onSelected(ComposerAction.singing),
                        icon: const MicrophoneIcon(),
                      ),
                    IconButton(
                      tooltip: '分享视频',
                      onPressed: () => widget.onSelected(ComposerAction.video),
                      icon: const Icon(Icons.video_library_outlined),
                    ),
                    IconButton(
                      tooltip: widget.deepThinking ? '关闭深度思考' : '开启深度思考',
                      onPressed: () =>
                          widget.onSelected(ComposerAction.thinking),
                      icon: ThinkingIcon(
                        color: widget.deepThinking ? thinkingColor : null,
                      ),
                    ),
                    IconButton(
                      tooltip: '返回加号菜单',
                      onPressed: () => setState(() => _showTools = false),
                      icon: const Icon(Icons.arrow_back_rounded),
                    ),
                  ]
                : [
                    IconButton(
                      tooltip: '表情包',
                      onPressed: () =>
                          widget.onSelected(ComposerAction.sticker),
                      icon: const Icon(Icons.emoji_emotions_outlined),
                    ),
                    IconButton(
                      tooltip: '发送图片',
                      onPressed: () => widget.onSelected(ComposerAction.image),
                      icon: const Icon(Icons.add_photo_alternate_outlined),
                    ),
                    IconButton(
                      tooltip: '工具',
                      onPressed: () => setState(() => _showTools = true),
                      icon: Icon(
                        Icons.handyman_outlined,
                        color: widget.deepThinking ? thinkingColor : null,
                      ),
                    ),
                  ],
          ),
        ),
      ),
    ),
  );
}
