import 'package:flutter/material.dart';

import '../../widgets/thinking_icon.dart';

enum ComposerAction { sticker, image, video, thinking }

class ChatComposerTools extends StatelessWidget {
  const ChatComposerTools({
    super.key,
    required this.availableHeight,
    required this.deepThinking,
    required this.onSelected,
  });

  final double availableHeight;
  final bool deepThinking;
  final ValueChanged<ComposerAction> onSelected;

  @override
  Widget build(BuildContext context) => Material(
    elevation: 8,
    color: Theme.of(
      context,
    ).colorScheme.surfaceContainerHighest.withValues(alpha: 0.98),
    shape: const StadiumBorder(),
    child: ConstrainedBox(
      constraints: BoxConstraints(maxHeight: availableHeight),
      child: SingleChildScrollView(
        primary: false,
        padding: const EdgeInsets.symmetric(vertical: 5),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            IconButton(
              tooltip: '表情包',
              onPressed: () => onSelected(ComposerAction.sticker),
              icon: const Icon(Icons.emoji_emotions_outlined),
            ),
            IconButton(
              tooltip: '发送图片',
              onPressed: () => onSelected(ComposerAction.image),
              icon: const Icon(Icons.add_photo_alternate_outlined),
            ),
            IconButton(
              tooltip: '分享视频',
              onPressed: () => onSelected(ComposerAction.video),
              icon: const Icon(Icons.video_library_outlined),
            ),
            IconButton(
              tooltip: deepThinking ? '关闭深度思考' : '开启深度思考',
              onPressed: () => onSelected(ComposerAction.thinking),
              icon: ThinkingIcon(color: deepThinking ? thinkingColor : null),
            ),
          ],
        ),
      ),
    ),
  );
}
