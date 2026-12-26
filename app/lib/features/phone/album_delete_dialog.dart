import 'package:flutter/material.dart';

enum AlbumDeleteChoice { album, albumAndLibrary }

class AlbumDeleteDialog extends StatefulWidget {
  const AlbumDeleteDialog({super.key, required this.managedCopy});

  final bool managedCopy;

  @override
  State<AlbumDeleteDialog> createState() => _AlbumDeleteDialogState();
}

class _AlbumDeleteDialogState extends State<AlbumDeleteDialog> {
  bool _removeCopy = false;

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: const Text('删除这张收藏？'),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text('这会从本地相册移除图片，原聊天消息仍保留。'),
        if (widget.managedCopy)
          CheckboxListTile(
            value: _removeCopy,
            onChanged: (v) => setState(() => _removeCopy = v ?? false),
            contentPadding: EdgeInsets.zero,
            controlAffinity: ListTileControlAffinity.leading,
            title: const Text('同时删除图片库副本'),
            subtitle: const Text('其他地方还在用的图会保留。删除后，旧轻量备份可能只能恢复预览。'),
          ),
      ],
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        onPressed: () => Navigator.pop(context, widget.managedCopy && _removeCopy
            ? AlbumDeleteChoice.albumAndLibrary
            : AlbumDeleteChoice.album),
        child: const Text('删除'),
      ),
    ],
  );
}
