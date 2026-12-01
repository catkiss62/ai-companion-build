import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import '../../core/platform/android_bridge.dart';

class RestoreTraceExportButton extends StatefulWidget {
  const RestoreTraceExportButton({super.key});
  @override
  State<RestoreTraceExportButton> createState() =>
      _RestoreTraceExportButtonState();
}

class _RestoreTraceExportButtonState extends State<RestoreTraceExportButton> {
  bool exporting = false;
  Future<void> export() async {
    if (exporting) return;
    setState(() => exporting = true);
    File? file;
    String? message;
    try {
      final android = AndroidBridge.instance;
      final attempts = await android.backupRestoreRecent();
      if (attempts.isEmpty) {
        message = '暂无读档记录';
      } else {
        final name =
            'ai_companion_restore_${DateTime.now().millisecondsSinceEpoch}.txt';
        file = File('${(await getTemporaryDirectory()).path}/$name');
        await file.writeAsString(
          const JsonEncoder.withIndent('  ').convert(attempts),
        );
        if (await android.saveDiagnosticReport(
          sourcePath: file.path,
          suggestedName: name,
        )) {
          message = '已导出最近读档记录';
        }
      }
    } catch (_) {
      message = '读档记录导出失败';
    } finally {
      try {
        await file?.delete();
      } on FileSystemException {
        /* Cache cleanup. */
      }
      if (mounted) {
        setState(() => exporting = false);
        if (message != null)
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text(message)));
      }
    }
  }

  @override
  Widget build(BuildContext context) => Align(
    alignment: Alignment.centerLeft,
    child: TextButton.icon(
      onPressed: exporting ? null : export,
      icon: const Icon(Icons.timer_outlined),
      label: const Text('单独导出最近三次读档记录'),
    ),
  );
}
