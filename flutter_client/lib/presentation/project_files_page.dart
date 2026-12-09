import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../application/auth_controller.dart';
import '../infrastructure/agent/agent_project_client.dart';
import '../application/github_controller.dart';
import '../infrastructure/auth/cloud_auth_client.dart';
import '../infrastructure/github/github_client.dart';
import '../domain/models/github_binding.dart';
import 'github_settings_page.dart';
import 'saved_file_actions.dart';

final agentProjectClientProvider = Provider<AgentProjectClient>(
  (ref) => AgentProjectClient(ref.watch(authenticatedClientProvider)),
);

/// 只取路径最后一段文件名，避免把应用私有目录的绝对路径暴露给用户。
String _fileName(String path) => path.split(RegExp(r'[\\/]')).last;

/// 顶部标题优先用会话标题，其次用创建时间，最后退回通用文案，避免把
/// `1/desktop-1795521330377` 这类内部路径直接展示给用户。
String _projectFilesTitle(String? title, DateTime? createdAt) {
  final trimmed = title?.trim();
  if (trimmed != null && trimmed.isNotEmpty) return trimmed;
  if (createdAt != null) {
    final local = createdAt.toLocal();
    String two(int value) => value.toString().padLeft(2, '0');
    return '项目文件 · 创建于 ${two(local.hour)}:${two(local.minute)}';
  }
  return '项目文件';
}

class ProjectFilesPage extends ConsumerStatefulWidget {
  const ProjectFilesPage({
    super.key,
    required this.project,
    this.title,
    this.createdAt,
  });
  final String project;
  final String? title;
  final DateTime? createdAt;
  @override
  ConsumerState<ProjectFilesPage> createState() => _ProjectFilesPageState();
}

class _ProjectFilesPageState extends ConsumerState<ProjectFilesPage> {
  List<String> paths = [];
  bool loading = true;
  bool downloading = false;
  String? error;
  String? downloadError;
  String? savedPath;
  bool githubSaving = false;
  bool openingSettings = false;
  String? githubMessage;
  String? githubError;
  GithubBinding? githubBinding;
  int bytes = 0;
  int request = 0;
  // Bumped on account change so late GitHub/download responses cannot write
  // the previous account's state into the new account's page.
  int _epoch = 0;

  @override
  void initState() {
    super.initState();
    Future.microtask(() {
      load();
      loadGithub();
    });
  }

  Future<void> load() async {
    if (!mounted) return;
    final version = ++request;
    setState(() {
      loading = true;
      error = null;
    });
    try {
      final result = await ref
          .read(agentProjectClientProvider)
          .files(widget.project);
      if (mounted && request == version) {
        setState(() {
          paths = result;
          loading = false;
        });
      }
    } catch (_) {
      if (mounted && request == version) {
        setState(() {
          loading = false;
          error = '文件列表加载失败，请重试';
        });
      }
    }
  }

  void _resetAccount() {
    _epoch++;
    setState(() {
      paths = [];
      githubBinding = null;
      bytes = 0;
      savedPath = null;
      downloadError = null;
      githubMessage = null;
      githubError = null;
      error = null;
      downloading = false;
      githubSaving = false;
    });
    load();
    loadGithub();
  }

  Future<void> loadGithub() async {
    final epoch = _epoch;
    try {
      final binding = await ref.read(githubClientProvider).load();
      if (!mounted || epoch != _epoch) return;
      setState(() => githubBinding = binding);
    } catch (_) {
      if (!mounted || epoch != _epoch) return;
      setState(() => githubBinding = null);
    }
  }

  Future<void> openGithubSettings() async {
    if (openingSettings) return;
    setState(() => openingSettings = true);
    try {
      await Navigator.of(
        context,
      ).push(MaterialPageRoute(builder: (_) => const GithubSettingsPage()));
      if (mounted) await loadGithub();
    } finally {
      if (mounted) setState(() => openingSettings = false);
    }
  }

  Future<void> download() async {
    final epoch = _epoch;
    setState(() {
      downloading = true;
      bytes = 0;
      downloadError = null;
      savedPath = null;
    });
    try {
      final path = await ref.read(agentProjectClientProvider).download(
        widget.project,
        (count) {
          if (mounted && epoch == _epoch) setState(() => bytes = count);
        },
        active: () => mounted && epoch == _epoch,
        fileName: widget.title,
      );
      if (mounted && epoch == _epoch) setState(() => savedPath = path);
    } catch (error) {
      if (mounted && epoch == _epoch) {
        setState(
          () => downloadError = error is StateError
              ? error.message
              : error is CloudAuthException
              ? error.message
              : '下载未完成，请重试',
        );
      }
    } finally {
      if (mounted && epoch == _epoch) setState(() => downloading = false);
    }
  }

  Future<void> pushToGithub() async {
    if (githubSaving || paths.isEmpty || githubBinding?.useGithub != true) {
      return;
    }
    final epoch = _epoch;
    setState(() {
      githubSaving = true;
      githubError = null;
      githubMessage = null;
    });
    try {
      if (paths.length > 200) {
        throw StateError('too many files');
      }
      final files = <String, String>{};
      final client = ref.read(agentProjectClientProvider);
      for (final path in paths) {
        if (path.contains('..') || path.startsWith('/')) continue;
        files[path] = await client.read(widget.project, path);
      }
      if (epoch != _epoch) return;
      if (files.isEmpty) throw StateError('no files');
      final result = await ref
          .read(githubClientProvider)
          .saveProject(
            projectName: githubRepoNameFromProject(widget.project),
            projectDescription: '',
            projectData: jsonEncode(files),
          );
      if (!mounted || epoch != _epoch) return;
      setState(() {
        githubMessage =
            result['repo_url'] as String? ??
            result['message'] as String? ??
            '已保存';
      });
    } catch (_) {
      if (mounted && epoch == _epoch) {
        setState(() => githubError = 'GitHub 推送失败，请先在设置中保存并启用凭据');
      }
    } finally {
      if (mounted && epoch == _epoch) setState(() => githubSaving = false);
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
          key: PageStorageKey(path),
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
            builder: (_) =>
                _FilePreviewPage(project: widget.project, path: path),
          ),
        ),
      );
    }).toList();
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(
      authControllerProvider.select((s) => s.session?.accessTokenRef),
      (_, __) => _resetAccount(),
    );
    ref.listen(apiBaseUrlProvider, (_, __) => _resetAccount());
    return Scaffold(
      appBar: AppBar(
        title: const Text('项目文件'),
        actions: [
          IconButton(
            tooltip: '刷新文件',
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
                Text(_projectFilesTitle(widget.title, widget.createdAt)),
                FilledButton.icon(
                  onPressed: downloading ? null : download,
                  icon: const Icon(Icons.download),
                  label: Text(downloading ? '已下载 $bytes 字节' : '下载 ZIP 到应用文档'),
                ),
                if (savedPath != null) ...[
                  SelectableText('已保存到应用文档：${_fileName(savedPath!)}'),
                  const Text('如需在手机文件管理器中查看，请点击「导出到...」保存到下载目录。'),
                  SavedFileActions(
                    path: savedPath!,
                    onExported: (message) {
                      // The system save dialog already confirmed the write.
                      // Leaving this page open made users think the export
                      // never finished, so close it and hand the result to the
                      // caller's still-alive ScaffoldMessenger. Guard against
                      // popping the root route when the page is opened alone.
                      final navigator = Navigator.of(context);
                      if (navigator.canPop()) navigator.pop(message);
                    },
                  ),
                ],
                if (downloadError != null)
                  Text(
                    downloadError!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                if (githubBinding?.useGithub == true)
                  FilledButton.icon(
                    key: const Key('githubSaveProject'),
                    onPressed: githubSaving || loading || paths.isEmpty
                        ? null
                        : pushToGithub,
                    icon: const Icon(Icons.cloud_upload_outlined),
                    label: Text(githubSaving ? '正在推送到 GitHub' : '推送到 GitHub'),
                  )
                else
                  TextButton(
                    key: const Key('githubSettingsFromFiles'),
                    onPressed: openingSettings ? null : openGithubSettings,
                    child: Text(
                      githubBinding == null
                          ? 'GitHub 配置未加载，前往设置'
                          : '未启用 GitHub 保存，前往设置',
                    ),
                  ),
                if (githubMessage != null) SelectableText(githubMessage!),
                if (githubError != null)
                  Text(
                    githubError!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
              ],
            ),
          ),
          if (loading) ...[
            const LinearProgressIndicator(),
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Text('正在读取项目文件…'),
            ),
          ],
          if (!loading && error != null)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Row(
                children: [
                  Icon(
                    Icons.error_outline,
                    size: 18,
                    color: Theme.of(context).colorScheme.error,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      error!,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ),
                  TextButton(
                    key: const Key('projectFilesRetryButton'),
                    onPressed: load,
                    child: const Text('重试'),
                  ),
                ],
              ),
            ),
          if (!loading && error == null && paths.isEmpty)
            const Text('项目暂未返回可预览文件。'),
          Expanded(child: ListView(children: tree(paths))),
        ],
      ),
    );
  }
}

class _FilePreviewPage extends ConsumerStatefulWidget {
  const _FilePreviewPage({required this.project, required this.path});
  final String project;
  final String path;
  @override
  ConsumerState<_FilePreviewPage> createState() => _FilePreviewPageState();
}

class _FilePreviewPageState extends ConsumerState<_FilePreviewPage> {
  Future<String>? content;

  void _reload() {
    setState(() {
      content = ref
          .read(agentProjectClientProvider)
          .read(widget.project, widget.path);
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    content ??= ref
        .read(agentProjectClientProvider)
        .read(widget.project, widget.path);
  }

  @override
  Widget build(BuildContext context) {
    // The cached future belongs to the account that opened this page; reload it
    // so the next account does not keep reading the previous account's file.
    ref.listen(
      authControllerProvider.select((s) => s.session?.accessTokenRef),
      (_, __) => _reload(),
    );
    ref.listen(apiBaseUrlProvider, (_, __) => _reload());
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
                onPressed: () => setState(
                  () => content = ref
                      .read(agentProjectClientProvider)
                      .read(widget.project, widget.path),
                ),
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
