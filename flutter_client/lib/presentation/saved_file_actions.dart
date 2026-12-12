import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../infrastructure/export/file_exporter.dart';

/// 只取路径最后一段文件名，避免把 SAF 文档 URI 或私有目录路径直接展示给用户。
String _fileName(String path) => path.split(RegExp(r'[\\/]')).last;

/// Export action for a file already written to the app documents directory.
class SavedFileActions extends ConsumerStatefulWidget {
  const SavedFileActions({super.key, required this.path, this.onExported});
  final String path;
  /// Called after the file reaches the user's chosen location, so the host page
  /// can close itself once the export it was waiting for is complete.
  final ValueChanged<String>? onExported;
  @override
  ConsumerState<SavedFileActions> createState() => _SavedFileActionsState();
}

class _SavedFileActionsState extends ConsumerState<SavedFileActions> {
  bool busy = false;
  String? message;

  Future<void> _export() async {
    if (busy) return;
    setState(() {
      busy = true;
      message = null;
    });
    try {
      final target = await ref.read(fileExporterProvider).save(widget.path);
      if (!mounted) return;
      final exported = target != null;
      setState(
        () => message = !exported
            ? '已取消导出'
            : '已导出到你选择的位置：${_fileName(widget.path)}',
      );
      if (exported) {
        widget.onExported?.call('已导出到你选择的位置：${_fileName(widget.path)}');
      }
    } on FileExportException catch (e) {
      if (mounted) setState(() => message = e.message);
    } catch (e) {
      if (mounted) setState(() => message = '导出失败：$e');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      TextButton.icon(
        onPressed: busy ? null : _export,
        icon: const Icon(Icons.save_alt),
        label: Text(busy ? '导出中...' : '导出到...'),
      ),
      if (message != null) SelectableText(message!),
    ],
  );
}
