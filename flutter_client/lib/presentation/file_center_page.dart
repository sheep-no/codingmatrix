import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../application/auth_controller.dart';
import '../application/active_capability.dart';
import '../infrastructure/export/downloads_saver.dart';
import '../infrastructure/share/file_sharer.dart';
import '../utils/server_time.dart';
import 'shell_scaffold.dart';

typedef DownloadWriter = Future<String> Function(
  http.StreamedResponse response,
  String name,
);

Future<String> _writeDownload(
  http.StreamedResponse response,
  String name,
) async {
  final folder = await getTemporaryDirectory();
  final output = File('${folder.path}/$name');
  await output.writeAsBytes(await response.stream.toBytes(), flush: true);
  return output.path;
}

final fileDownloadWriterProvider = Provider<DownloadWriter>(
  (ref) => _writeDownload,
);

class FileCenterPage extends ConsumerStatefulWidget {
  const FileCenterPage({super.key});
  @override
  ConsumerState<FileCenterPage> createState() => _FileCenterPageState();
}

class _FileCenterPageState extends ConsumerState<FileCenterPage> {
  bool busy = false;
  bool loading = false;
  bool refreshing = false;
  String? message;
  // Which operation holds [busy]. Uploads, downloads, sharing and deleting
  // share one lock so only one runs at a time, but the top button must only say
  // "上传中..." while an upload is actually running.
  String? _operation;
  // Retry callback for the last failed action, so a transient network error is
  // not a dead end.
  VoidCallback? _retry;
  final files = <Map<String, dynamic>>[];
  final _searchController = TextEditingController();
  String _query = '';
  String _kind = 'all';
  String _sort = 'newest';
  // Bumped on account change so a late upload/download result cannot land in
  // the next account's page state.
  int _epoch = 0;
  String _lastActive = 'agent';

  @override
  void initState() {
    super.initState();
    _lastActive = ref.read(activeCapabilityProvider);
    Future.microtask(_loadFiles);
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  // 从服务端拉取当前账号已上传的文件，避免换设备/重登后看不到历史文件。
  Future<bool> _loadFiles() async {
    final epoch = _epoch;
    if (!mounted) return false;
    setState(() {
      loading = true;
      message = null;
      _retry = null;
    });
    try {
      final api = ref.read(authenticatedClientProvider);
      final records = await api.listFiles();
      if (!mounted || epoch != _epoch) return false;
      setState(() {
        // 合并服务端记录与本地刚上传的记录，按 id（或文件名）去重。
        // 这样既能看到账号历史文件，也不会因为刷新丢掉刚上传、服务端
        // 尚未体现在本次响应里的记录。
        final seen = <String>{};
        final merged = <Map<String, dynamic>>[];
        for (final record in [...records, ...files]) {
          final key = _fileId(record).isNotEmpty
              ? _fileId(record)
              : '${record['filename']}';
          if (seen.add(key)) merged.add(record);
        }
        files
          ..clear()
          ..addAll(merged);
      });
      return true;
    } catch (e) {
      if (mounted && epoch == _epoch) {
        setState(() {
          message = '读取文件列表失败：$e';
          _retry = () {
            _loadFiles();
          };
        });
      }
      return false;
    } finally {
      if (mounted && epoch == _epoch) setState(() => loading = false);
    }
  }

  Future<void> _refresh() async {
    if (busy || refreshing) return;
    final epoch = _epoch;
    setState(() => refreshing = true);
    final ok = await _loadFiles();
    if (!mounted || epoch != _epoch) return;
    setState(() => refreshing = false);
    if (!ok) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        const SnackBar(
          content: Text('已刷新文件列表'),
          duration: Duration(seconds: 2),
        ),
      );
  }

  Future<void> upload() async {
    // Hold busy across the picker too, otherwise a second tap opens another
    // picker while the first is still open.
    if (busy) return;
    final epoch = _epoch;
    setState(() {
      busy = true;
      _operation = 'upload';
      _retry = null;
      message = null;
    });
    FilePickerResult? picked;
    try {
      picked = await FilePicker.platform.pickFiles(allowMultiple: true);
    } catch (e) {
      if (mounted && epoch == _epoch) {
        setState(() {
          busy = false;
          _operation = null;
          message = '选择文件失败：$e';
        });
      }
      return;
    }
    if (picked == null) {
      if (mounted && epoch == _epoch) {
        setState(() {
          busy = false;
          _operation = null;
        });
      }
      return;
    }
    if (!mounted || epoch != _epoch) return;
    var duplicates = 0;
    try {
      for (final file in picked.files) {
        if (file.path == null) continue;
        final api = ref.read(authenticatedClientProvider);
        final result = file.size > 10 * 1024 * 1024
            ? await api.uploadFileResumable(file.path!)
            : await api.uploadFile(file.path!);
        if (!mounted || epoch != _epoch) return;
        final record = _fileRecord(result, file);
        final id = _fileId(record);
        // The backend deduplicates by content hash and returns the existing
        // record. Adding it again silently looked like "nothing happened"; count
        // it so the user gets an explicit duplicate notice below.
        final alreadyListed =
            id.isNotEmpty && files.any((item) => _fileId(item) == id);
        if (alreadyListed) {
          duplicates++;
        } else {
          setState(() => files.add(record));
        }
      }
      if (mounted && epoch == _epoch) {
        await _loadFiles();
        if (!mounted || epoch != _epoch) return;
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              content: Text(
                duplicates == 0
                    ? '上传完成'
                    : duplicates == 1
                    ? '该文件已存在，未重复上传'
                    : '$duplicates 个文件已存在，未重复上传',
              ),
              duration: Duration(seconds: 2),
            ),
          );
      }
    } catch (e) {
      if (mounted && epoch == _epoch) {
        setState(() {
          message = '上传失败：$e';
          _retry = upload;
        });
      }
    } finally {
      if (mounted && epoch == _epoch) {
        setState(() {
          busy = false;
          _operation = null;
        });
      }
    }
  }

  void _resetAccount() {
    _epoch++;
    ScaffoldMessenger.maybeOf(context)?.clearSnackBars();
    setState(() {
      files.clear();
      message = null;
      busy = false;
      loading = false;
      refreshing = false;
      _operation = null;
      _retry = null;
    });
    // 切到新账号后重新拉取该账号的文件，而不是沿用上一个账号的列表。
    Future.microtask(_loadFiles);
  }

  String _fileId(Map<String, dynamic> file) =>
      '${file['file_id'] ?? file['id'] ?? ''}';

  // Resumable responses wrap the record in an envelope. Normal uploads are
  // flat, so unwrapping here keeps the list rendering independent of shape.
  Map<String, dynamic> _flattenRecord(Map<String, dynamic> file) {
    for (final key in const ['file', 'data', 'result']) {
      final nested = file[key];
      if (nested is Map) {
        return _flattenRecord(Map<String, dynamic>.from(nested));
      }
    }
    return file;
  }

  Map<String, dynamic> _fileRecord(
    Map<String, dynamic> result,
    PlatformFile picked,
  ) {
    final record = _flattenRecord(result);
    final localName = picked.name.trim();
    final serverName = _cleanName(record['filename'] ?? record['name']);
    if (localName.isNotEmpty && serverName == null) {
      record['filename'] = localName;
    }
    record['file_size'] ??= picked.size;
    // Keep the fabricated fallback in UTC so `parseServerTime` treats it as
    // server time instead of shifting it by the device offset.
    record['created_at'] ??= DateTime.now().toUtc().toIso8601String();
    return record;
  }

  // A server id or download path is not a usable display name.
  String? _cleanName(Object? value) {
    final name = '${value ?? ''}'.trim();
    if (name.isEmpty) return null;
    if (RegExp(r'^\d+$').hasMatch(name)) return null;
    if (name.startsWith('/') ||
        name.startsWith('http://') ||
        name.startsWith('https://')) {
      return null;
    }
    return name;
  }

  // FileUploadResponse exposes `filename`; resumable/legacy payloads may use `name`.
  String _displayName(Map<String, dynamic> file, String id) {
    for (final key in const ['filename', 'name', 'original_name']) {
      final name = _cleanName(file[key]);
      if (name != null && name != id) return name;
    }
    return '未命名文件';
  }

  String _safeName(String name) {
    final safe = name.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim();
    return safe.isEmpty ? 'download' : safe;
  }

  String _mimeType(String name) {
    final extension = name.contains('.')
        ? name.split('.').last.toLowerCase()
        : '';
    return switch (extension) {
      'txt' || 'log' => 'text/plain',
      'md' => 'text/markdown',
      'html' || 'htm' => 'text/html',
      'css' => 'text/css',
      'csv' => 'text/csv',
      'json' => 'application/json',
      'xml' => 'application/xml',
      'pdf' => 'application/pdf',
      'zip' => 'application/zip',
      'png' => 'image/png',
      'jpg' || 'jpeg' => 'image/jpeg',
      'gif' => 'image/gif',
      'webp' => 'image/webp',
      'svg' => 'image/svg+xml',
      'mp3' => 'audio/mpeg',
      'mp4' => 'video/mp4',
      'doc' => 'application/msword',
      'docx' => 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
      'xls' => 'application/vnd.ms-excel',
      'xlsx' =>
        'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
      'ppt' => 'application/vnd.ms-powerpoint',
      'pptx' => 'application/vnd.openxmlformats-officedocument.presentationml.presentation',
      'apk' => 'application/vnd.android.package-archive',
      _ => 'application/octet-stream',
    };
  }

  String _formatSize(Object? value) {
    final bytes = value is num ? value.toInt() : int.tryParse('${value ?? ''}');
    if (bytes == null || bytes < 0) return '大小未知';
    if (bytes < 1024) return '$bytes B';
    const units = ['KB', 'MB', 'GB', 'TB'];
    var size = bytes / 1024;
    var unit = 0;
    while (size >= 1024 && unit < units.length - 1) {
      size /= 1024;
      unit++;
    }
    final text = size >= 10 ? size.toStringAsFixed(0) : size.toStringAsFixed(1);
    return '$text ${units[unit]}';
  }

  String _formatTime(Object? value) {
    final time = parseServerTime(value);
    if (time == null) return '时间未知';
    String two(int part) => part.toString().padLeft(2, '0');
    return '${time.year}-${two(time.month)}-${two(time.day)} '
        '${two(time.hour)}:${two(time.minute)}';
  }

  String _extensionOf(Map<String, dynamic> file) {
    final name = _displayName(file, _fileId(file));
    if (!name.contains('.')) return '';
    return name.split('.').last.toLowerCase();
  }

  String _kindOf(Map<String, dynamic> file) {
    const images = {'png', 'jpg', 'jpeg', 'gif', 'webp', 'svg', 'bmp'};
    const documents = {
      'txt',
      'log',
      'md',
      'html',
      'htm',
      'css',
      'csv',
      'json',
      'xml',
      'pdf',
      'doc',
      'docx',
      'xls',
      'xlsx',
      'ppt',
      'pptx',
    };
    final extension = _extensionOf(file);
    if (images.contains(extension)) return 'image';
    if (documents.contains(extension)) return 'document';
    return 'other';
  }

  /// Group identical names apart by naming where the file came from and its
  /// unique id. Two report.txt uploads used to look completely identical.
  String _sourceLabel(Map<String, dynamic> file, String id) {
    final conversation = int.tryParse('${file['conversation_id'] ?? ''}');
    if (conversation != null && conversation > 0) {
      return '会话 $conversation';
    }
    if (id.isNotEmpty) return '文件 #$id';
    return '来源未知';
  }

  /// Only duplicate names need a source tag. Tagging every row with an id would
  /// turn a useful disambiguator into extra visual noise.
  bool _hasDuplicateName(Map<String, dynamic> file) {
    final name = _displayName(file, _fileId(file)).toLowerCase();
    return files.where((other) {
          return _displayName(other, _fileId(other)).toLowerCase() == name;
        }).length >
        1;
  }

  List<Map<String, dynamic>> _visibleFiles() {
    final query = _query.trim().toLowerCase();
    final filtered = files.where((file) {
      if (_kind != 'all' && _kindOf(file) != _kind) return false;
      if (query.isEmpty) return true;
      return _displayName(file, _fileId(file)).toLowerCase().contains(query);
    }).toList();
    final sorted = [...filtered];
    sorted.sort((a, b) {
      switch (_sort) {
        case 'oldest':
          return _timeValue(a).compareTo(_timeValue(b));
        case 'name':
          return _displayName(
            a,
            _fileId(a),
          ).toLowerCase().compareTo(_displayName(b, _fileId(b)).toLowerCase());
        case 'size':
          return _sizeValue(b).compareTo(_sizeValue(a));
        default:
          return _timeValue(b).compareTo(_timeValue(a));
      }
    });
    return sorted;
  }

  DateTime _timeValue(Map<String, dynamic> file) =>
      parseServerTime(file['created_at']) ??
      DateTime.fromMillisecondsSinceEpoch(0);

  int _sizeValue(Map<String, dynamic> file) {
    final value = file['file_size'];
    return value is num ? value.toInt() : int.tryParse('${value ?? ''}') ?? 0;
  }

  Future<void> download(Map<String, dynamic> file) async {
    final id = _fileId(file);
    if (id.isEmpty || busy) return;
    final epoch = _epoch;
    setState(() {
      busy = true;
      _operation = 'download';
      _retry = null;
      message = '下载中...';
    });
    try {
      final local = await _downloadToPath(file);
      final saver = ref.read(downloadsSaverProvider);
      DownloadsSaveResult? saved;
      if (saver.isSupported) {
        try {
          saved = await saver.save(
            local.path,
            fileName: local.name,
            mimeType: _mimeType(local.name),
          );
        } catch (_) {
          saved = null;
        }
      }
      if (saved == null) {
        await ref
            .read(fileSharerProvider)
            .share(local.path, subject: local.name);
      }
      if (mounted && epoch == _epoch) {
        setState(() => message = null);
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              content: Text(
                saved == null
                    ? '下载完成，请选择要使用的应用'
                    : saved.overwritten
                    ? '已覆盖同名文件 Download/${saved.fileName}'
                    : '已保存到下载目录',
              ),
              duration: Duration(seconds: 2),
            ),
          );
      }
    } catch (e) {
      if (mounted && epoch == _epoch) {
        setState(() {
          message = e is FileShareException
              ? '下载完成，但无法打开分享：${e.message}'
              : '下载失败：$e';
          _retry = () => download(file);
        });
      }
    } finally {
      if (mounted && epoch == _epoch) {
        setState(() {
          busy = false;
          _operation = null;
        });
      }
    }
  }

  Future<({String name, String path})> _downloadToPath(
    Map<String, dynamic> file,
  ) async {
    final id = _fileId(file);
    final api = ref.read(authenticatedClientProvider);
    final response = await api.send(
      http.Request(
        'GET',
        Uri.parse(api.auth.baseUrl).resolve('/api/v1/files/$id/download'),
      ),
    );
    if (response.statusCode != 200) {
      throw StateError('文件下载失败（HTTP ${response.statusCode}）');
    }
    final name = _safeName(_displayName(file, id));
    final path = await ref.read(fileDownloadWriterProvider)(response, name);
    return (name: name, path: path);
  }

  Future<void> share(Map<String, dynamic> file) async {
    final id = _fileId(file);
    if (id.isEmpty || busy) return;
    final epoch = _epoch;
    setState(() {
      busy = true;
      _operation = 'share';
      _retry = null;
      message = '正在下载文件...';
    });
    try {
      final local = await _downloadToPath(file);
      if (mounted && epoch == _epoch) {
        setState(() => message = '正在打开分享面板...');
      }
      await ref.read(fileSharerProvider).share(local.path, subject: local.name);
      if (mounted && epoch == _epoch) {
        setState(() => message = null);
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            const SnackBar(
              content: Text('已打开分享面板'),
              duration: Duration(seconds: 2),
            ),
          );
      }
    } catch (e) {
      if (mounted && epoch == _epoch) {
        setState(() {
          message = e is FileShareException ? '分享失败：${e.message}' : '分享失败：$e';
          _retry = () => share(file);
        });
      }
    } finally {
      if (mounted && epoch == _epoch) {
        setState(() {
          busy = false;
          _operation = null;
        });
      }
    }
  }

  Future<void> delete(Map<String, dynamic> file) async {
    final id = _fileId(file);
    final numericId = int.tryParse(id);
    if (numericId == null || busy) return;
    final epoch = _epoch;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('删除文件'),
        content: Text('确定删除「${_displayName(file, id)}」吗？删除后无法再下载。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || epoch != _epoch) return;
    setState(() {
      busy = true;
      _operation = 'delete';
      _retry = null;
      message = '删除中...';
    });
    try {
      final api = ref.read(authenticatedClientProvider);
      await api.deleteFile(numericId);
      if (!mounted || epoch != _epoch) return;
      setState(() {
        files.removeWhere((item) => _fileId(item) == id);
        message = null;
      });
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          const SnackBar(
            content: Text('文件已删除'),
            duration: Duration(seconds: 2),
          ),
        );
    } catch (e) {
      if (mounted && epoch == _epoch) {
        setState(() {
          message = '删除失败：$e';
          _retry = () => delete(file);
        });
      }
    } finally {
      if (mounted && epoch == _epoch) {
        setState(() {
          busy = false;
          _operation = null;
        });
      }
    }
  }

  void _showDetail(Map<String, dynamic> file) {
    final id = _fileId(file);
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('文件详情'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('文件名', style: TextStyle(fontWeight: FontWeight.bold)),
              const SizedBox(height: 4),
              SelectableText(_displayName(file, id)),
              const SizedBox(height: 12),
              Text('大小：${_formatSize(file['file_size'])}'),
              const SizedBox(height: 4),
              Text('上传时间：${_formatTime(file['created_at'])}'),
              if (id.isNotEmpty) ...[
                const SizedBox(height: 4),
                SelectableText('文件 ID：$id'),
              ],
            ],
          ),
        ),
        actions: [
          TextButton.icon(
            onPressed: busy
                ? null
                : () {
                    Navigator.pop(dialogContext);
                    download(file);
                  },
            icon: const Icon(Icons.download, size: 18),
            label: const Text('下载'),
          ),
          TextButton.icon(
            onPressed: busy
                ? null
                : () {
                    Navigator.pop(dialogContext);
                    share(file);
                  },
            icon: const Icon(Icons.share_outlined, size: 18),
            label: const Text('分享'),
          ),
          TextButton.icon(
            onPressed: busy
                ? null
                : () {
                    Navigator.pop(dialogContext);
                    delete(file);
                  },
            icon: const Icon(Icons.delete_outline, size: 18),
            label: const Text('删除'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(
      authControllerProvider.select((s) => s.session?.accessTokenRef),
      (_, __) => _resetAccount(),
    );
    ref.listen(apiBaseUrlProvider, (_, __) => _resetAccount());
    ref.listen(activeCapabilityProvider, (_, next) {
      final previous = _lastActive;
      _lastActive = next;
      // 文件中心常驻 IndexedStack，切回时不会重建；切回本页时重新拉取，
      // 这样在聊天页或别处上传的文件也能立即看到。
      if (next != 'files' || previous == 'files') return;
      if (!busy) _loadFiles();
    });
    return ShellScaffold(
      title: '文件中心',
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(
                // Keep the primary action compact instead of letting it fill a
                // tall row next to a small refresh icon.
                child: SizedBox(
                  height: 44,
                  child: FilledButton.icon(
                    onPressed: busy ? null : upload,
                    icon: const Icon(Icons.upload_file, size: 18),
                    label: Text(_operation == 'upload' ? '上传中...' : '选择文件上传'),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              SizedBox(
                width: 44,
                height: 44,
                child: IconButton(
                  tooltip: '刷新文件列表',
                  visualDensity: VisualDensity.compact,
                  onPressed: busy || loading || refreshing ? null : _refresh,
                  icon: refreshing
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(
                            key: Key('fileCenterRefreshSpinner'),
                            strokeWidth: 2,
                          ),
                        )
                      : const Icon(Icons.refresh),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            '这里展示当前账号上传的全部文件（含历史会话）；其他账号的文件不会出现在此列表。',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 4),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                Icons.info_outline,
                size: 15,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  '若系统文件选择器是网格视图、点卡片没反应，请切到列表视图，'
                  '或点卡片右下角的选择框后再确认。',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          TextField(
            key: const Key('fileCenterSearch'),
            controller: _searchController,
            onChanged: (value) => setState(() => _query = value),
            decoration: InputDecoration(
              isDense: true,
              prefixIcon: const Icon(Icons.search, size: 20),
              hintText: '搜索文件名',
              border: const OutlineInputBorder(),
              suffixIcon: _query.isEmpty
                  ? null
                  : IconButton(
                      key: const Key('fileCenterSearchClear'),
                      tooltip: '清空搜索',
                      icon: const Icon(Icons.close, size: 18),
                      onPressed: () => setState(() {
                        _searchController.clear();
                        _query = '';
                      }),
                    ),
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              for (final option in const [
                ('all', '全部'),
                ('document', '文档'),
                ('image', '图片'),
                ('other', '其他'),
              ])
                ChoiceChip(
                  key: Key('fileCenterKind_${option.$1}'),
                  label: Text(option.$2),
                  selected: _kind == option.$1,
                  onSelected: (_) => setState(() => _kind = option.$1),
                ),
              const SizedBox(width: 4),
              DropdownButton<String>(
                key: const Key('fileCenterSort'),
                value: _sort,
                underline: const SizedBox.shrink(),
                items: const [
                  DropdownMenuItem(value: 'newest', child: Text('最新上传')),
                  DropdownMenuItem(value: 'oldest', child: Text('最早上传')),
                  DropdownMenuItem(value: 'name', child: Text('文件名')),
                  DropdownMenuItem(value: 'size', child: Text('文件大小')),
                ],
                onChanged: (value) {
                  if (value != null) setState(() => _sort = value);
                },
              ),
            ],
          ),
          if (message != null || busy)
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (busy)
                  const Padding(
                    padding: EdgeInsets.only(top: 4, bottom: 6),
                    child: LinearProgressIndicator(
                      key: Key('fileCenterProgress'),
                    ),
                  ),
                if (message != null)
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          message!,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      if (_retry != null && !busy)
                        TextButton(
                          key: const Key('fileCenterRetryButton'),
                          onPressed: _retry,
                          child: const Text('重试'),
                        ),
                    ],
                  ),
              ],
            ),
          const Divider(),
          if (loading && files.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 24),
              child: Center(child: CircularProgressIndicator()),
            ),
          if (!loading && files.isEmpty)
            const ListTile(dense: true, title: Text('尚未上传文件')),
          if (!loading && files.isNotEmpty && _visibleFiles().isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 16),
              child: Text(
                '没有符合筛选条件的文件',
                key: const Key('fileCenterNoMatches'),
                style: Theme.of(context).textTheme.bodySmall,
              ),
            )
          else
            for (final file in _visibleFiles()) _fileRow(file),
        ],
      ),
    );
  }

  Widget _fileRow(Map<String, dynamic> file) {
    final theme = Theme.of(context);
    final id = _fileId(file);
    final name = _displayName(file, id);
    return Card(
      key: Key('fileRow_$id'),
      margin: const EdgeInsets.only(bottom: 8),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () => _showDetail(file),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                name,
                // Long names wrap to the full card width instead of ending in
                // an ellipsis while most of the row sits empty.
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodyLarge?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 4),
              Row(
                children: [
                  // One compact metadata line; the old break produced a
                  // dangling "·" at the end of its own line.
                  Expanded(
                    child: Text(
                      '${_formatSize(file['file_size'])} · '
                      '${_formatTime(file['created_at'])}',
                      key: Key('fileMeta_$id'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall,
                    ),
                  ),
                  if (_hasDuplicateName(file)) ...[
                    const SizedBox(width: 8),
                    _SourceTag(label: _sourceLabel(file, id)),
                  ],
                ],
              ),
              const SizedBox(height: 2),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                children: [
                  OutlinedButton.icon(
                    key: Key('fileShare_$id'),
                    onPressed: busy ? null : () => share(file),
                    style: OutlinedButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                    ),
                    icon: const Icon(Icons.share_outlined, size: 16),
                    label: const Text('分享'),
                  ),
                  OutlinedButton.icon(
                    key: Key('fileDownload_$id'),
                    onPressed: busy ? null : () => download(file),
                    style: OutlinedButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                    ),
                    icon: const Icon(Icons.download, size: 16),
                    label: const Text('下载'),
                  ),
                  OutlinedButton.icon(
                    key: Key('fileDelete_$id'),
                    onPressed: busy ? null : () => delete(file),
                    style: OutlinedButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      foregroundColor: theme.colorScheme.error,
                    ),
                    icon: const Icon(Icons.delete_outline, size: 16),
                    label: const Text('删除'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SourceTag extends StatelessWidget {
  const _SourceTag({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        child: Text(label, style: theme.textTheme.labelSmall),
      ),
    );
  }
}
