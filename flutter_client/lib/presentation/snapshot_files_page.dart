import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../application/agent_session_providers.dart';
import 'snapshot_tag.dart';

/// 只读查看某个快照（git tag）里的文件树，并支持从该快照恢复。
class SnapshotFilesPage extends ConsumerStatefulWidget {
  const SnapshotFilesPage({
    super.key,
    required this.sessionId,
    required this.tag,
    this.message,
  });

  final String sessionId;
  final String tag;
  final String? message;

  @override
  ConsumerState<SnapshotFilesPage> createState() => _SnapshotFilesPageState();
}

class _SnapshotFilesPageState extends ConsumerState<SnapshotFilesPage> {
  List<String> files = [];
  bool loading = true;
  bool restoring = false;
  String? error;

  @override
  void initState() {
    super.initState();
    Future.microtask(load);
  }

  Future<void> load() async {
    if (!mounted) return;
    setState(() {
      loading = true;
      error = null;
    });
    try {
      final result = await ref
          .read(agentSessionClientProvider)
          .snapshotFiles(widget.sessionId, widget.tag);
      if (mounted) {
        setState(() {
          files = result..sort();
          loading = false;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          loading = false;
          error = '快照文件加载失败，请重试';
        });
      }
    }
  }

  Future<void> restore() async {
    if (restoring) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('从快照恢复'),
        content: Text('将回滚到快照 ${widget.tag}，当前未提交修改可能丢失。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('确认恢复'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => restoring = true);
    try {
      await ref
          .read(agentSessionClientProvider)
          .rollback(widget.sessionId, widget.tag);
      if (!mounted) return;
      // 成功提示不能在即将关闭的快照页上弹：页面 pop 后它的 Scaffold 会被
      // 销毁，SnackBar 随之一并消失，用户只会看到页面直接返回、像没操作过。
      // 把结果带回会话详情页，由仍然存活的 ScaffoldMessenger 展示。
      Navigator.of(context).pop('已从快照恢复');
    } catch (e) {
      if (!mounted) return;
      setState(() {
        restoring = false;
        error = '恢复失败：$e';
      });
    }
  }

  List<Widget> tree(List<String> entries, [String prefix = '']) {
    final groups = <String, List<String>>{};
    for (final path in entries) {
      final rest = path.substring(prefix.length);
      final name = rest.split('/').first;
      groups.putIfAbsent(name, () => []).add(path);
    }
    return groups.entries.map((group) {
      final path = '$prefix${group.key}';
      if (group.value.any((value) => value.startsWith('$path/'))) {
        return ExpansionTile(
          key: PageStorageKey('snapshot:$path'),
          title: Text(group.key),
          leading: const Icon(Icons.folder_outlined),
          children: tree(group.value, '$path/'),
        );
      }
      return ListTile(
        title: Text(group.key),
        leading: const Icon(Icons.description_outlined),
        onTap: () => Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) => _SnapshotFilePreviewPage(
              sessionId: widget.sessionId,
              tag: widget.tag,
              path: path,
            ),
          ),
        ),
      );
    }).toList();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('快照文件'),
        actions: [
          IconButton(
            tooltip: '刷新快照文件',
            onPressed: loading ? null : load,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Tooltip(
                  message: widget.tag,
                  child: Text(
                    shortSnapshotTag(widget.tag),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (widget.message?.trim().isNotEmpty == true)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(widget.message!.trim()),
                  ),
                const SizedBox(height: 12),
                SizedBox(
                  // 与同页其余整行宽控件对齐，避免这里出现一个左对齐的胶囊按钮。
                  width: double.infinity,
                  child: FilledButton.icon(
                    onPressed: restoring ? null : restore,
                    icon: const Icon(Icons.restore),
                    label: Text(restoring ? '正在恢复' : '恢复此快照'),
                  ),
                ),
                if (error != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(
                      error!,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          if (loading) const LinearProgressIndicator(),
          if (!loading && error == null && files.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 16),
              child: Text('该快照没有可预览的文件。'),
            ),
          Expanded(child: ListView(children: tree(files))),
        ],
      ),
    );
  }
}

class _SnapshotFilePreviewPage extends ConsumerStatefulWidget {
  const _SnapshotFilePreviewPage({
    required this.sessionId,
    required this.tag,
    required this.path,
  });

  final String sessionId;
  final String tag;
  final String path;

  @override
  ConsumerState<_SnapshotFilePreviewPage> createState() =>
      _SnapshotFilePreviewPageState();
}

class _SnapshotFilePreviewPageState
    extends ConsumerState<_SnapshotFilePreviewPage> {
  Future<String>? content;

  void _reload() {
    setState(() {
      content = ref
          .read(agentSessionClientProvider)
          .snapshotFile(widget.sessionId, widget.tag, widget.path);
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    content ??= ref
        .read(agentSessionClientProvider)
        .snapshotFile(widget.sessionId, widget.tag, widget.path);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(widget.path)),
      body: FutureBuilder<String>(
        future: content,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const Center(child: CircularProgressIndicator());
          }
          if (snapshot.hasError) {
            return Center(
              child: TextButton(
                onPressed: _reload,
                child: const Text('文件读取失败，点击重试'),
              ),
            );
          }
          return SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: SelectableText(
              snapshot.data ?? '',
              style: const TextStyle(fontFamily: 'monospace'),
            ),
          );
        },
      ),
    );
  }
}
