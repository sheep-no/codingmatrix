// ignore_for_file: curly_braces_in_flow_control_structures
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;

import '../application/auth_controller.dart';
import '../application/workflow_controller.dart';
import '../domain/models/workflow_models.dart';
import '../infrastructure/export/file_exporter.dart';
import '../infrastructure/export/downloads_saver.dart';
import '../infrastructure/share/file_sharer.dart';
import '../infrastructure/workflow/workflow_client.dart';
import 'account_overlays.dart';
import 'dialog_controllers.dart';
import 'file_center_page.dart' show fileDownloadWriterProvider;
import 'shell_scaffold.dart';

/// Node payloads carry the actual prompt/answer in `content`/`prompt`, while
/// `result` uses the same shape. Render the text as the body and list routing
/// fields separately so neither card opens on a wall of raw JSON.
const _nodeBodyKeys = [
  'content',
  'prompt',
  'output',
  'text',
  'response',
  'query',
  'code',
];

const _nodeDetailLabels = <String, String>{
  'model': '模型',
  'agent': '角色',
  'provider': '服务商',
  'system_prompt': '系统提示',
  'output_variable': '输出变量',
  'input_variable': '输入变量',
  'language': '语言',
  'operation': '操作',
  'chart_type': '图表类型',
  'url': '地址',
  'method': '方法',
  'temperature': '温度',
  'max_tokens': '最大 Token',
  'top_p': 'Top P',
};

String _formatRestoredAt(DateTime time) {
  final local = time.toLocal();
  String two(int value) => value.toString().padLeft(2, '0');
  return '${local.year}-${two(local.month)}-${two(local.day)} '
      '${two(local.hour)}:${two(local.minute)}';
}

Widget _nodeDataView(
  Map<String, dynamic> data, {
  List<String> bodyKeys = _nodeBodyKeys,
}) {
  if (data.isEmpty) {
    return const Text('无');
  }
  final bodyKey = bodyKeys.firstWhere(
    (key) => data[key] is String && (data[key] as String).trim().isNotEmpty,
    orElse: () => '',
  );
  final body = bodyKey.isEmpty ? null : (data[bodyKey] as String).trim();
  final details = <Widget>[];
  for (final entry in _nodeDetailLabels.entries) {
    final value = data[entry.key];
    if (value == null) continue;
    final text = value is String ? value.trim() : '$value';
    if (text.isEmpty) continue;
    details.add(
      Padding(
        padding: const EdgeInsets.only(bottom: 4),
        child: Text(
          '${entry.value}：$text',
          style: const TextStyle(fontSize: 12),
        ),
      ),
    );
  }
  final rest = Map<String, dynamic>.from(data)
    ..removeWhere(
      (key, _) => key == bodyKey || _nodeDetailLabels.containsKey(key),
    );
  return Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      if (body != null) SelectableText(body),
      if (details.isNotEmpty) ...[
        if (body != null) const SizedBox(height: 8),
        ...details,
      ],
      if (rest.isNotEmpty) ...[
        if (body != null || details.isNotEmpty) const SizedBox(height: 8),
        SelectableText(
          const JsonEncoder.withIndent('  ').convert(rest),
          style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
        ),
      ],
    ],
  );
}

Widget _nodeResultView(Object? result) {
  if (result is Map) {
    final data = Map<String, dynamic>.from(result);
    final artifacts = data.remove('artifacts');
    final artifactList = artifacts is List
        ? artifacts
              .whereType<Map>()
              .map((e) => Map<String, dynamic>.from(e))
              .toList()
        : const <Map<String, dynamic>>[];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (data.isNotEmpty) _nodeDataView(data),
        if (artifactList.isNotEmpty) ...[
          if (data.isNotEmpty) const SizedBox(height: 8),
          _ArtifactList(artifacts: artifactList),
        ],
      ],
    );
  }
  return SelectableText('$result');
}

String _resultCopyText(Object? result) {
  if (result == null) return '';
  if (result is String) return result;
  try {
    return const JsonEncoder.withIndent('  ').convert(result);
  } catch (_) {
    return '$result';
  }
}

/// Bounded, internally scrollable result area with an explicit copy action.
///
/// A very long result rendered as an unbounded `SelectableText` inside the
/// page `ListView` steals vertical drags for text selection, so the page can
/// no longer scroll back to the top. Constraining the height keeps the page
/// scrollable and lets the result scroll on its own; the copy button covers
/// the common "grab the whole output" case.
class _ResultPanel extends StatelessWidget {
  const _ResultPanel({
    required this.title,
    required this.copyText,
    required this.child,
    this.maxHeight = 320,
  });

  final String title;
  final String copyText;
  final Widget child;
  final double maxHeight;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                title,
                style: Theme.of(context).textTheme.labelLarge,
              ),
            ),
            IconButton(
              key: const Key('workflowResultCopy'),
              tooltip: '复制结果',
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.copy_all_outlined, size: 18),
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: copyText));
                if (!context.mounted) return;
                ScaffoldMessenger.of(context)
                  ..hideCurrentSnackBar()
                  ..showSnackBar(
                    const SnackBar(
                      content: Text('已复制到剪贴板'),
                      duration: Duration(seconds: 2),
                    ),
                  );
              },
            ),
          ],
        ),
        const SizedBox(height: 4),
        Container(
          key: const Key('workflowResultScroll'),
          width: double.infinity,
          constraints: BoxConstraints(maxHeight: maxHeight),
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            border: Border.all(
              color: Theme.of(context).colorScheme.outlineVariant,
            ),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Scrollbar(
            child: SingleChildScrollView(child: child),
          ),
        ),
      ],
    );
  }
}

const _artifactTextExtensions = {
  '.txt',
  '.md',
  '.json',
  '.py',
  '.js',
  '.csv',
  '.log',
};
const _artifactPreviewMaxChars = 64 * 1024;

String _formatArtifactSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) {
    return '${(bytes / 1024).toStringAsFixed(1)} KB';
  }
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}

bool _isTextArtifact(Map<String, dynamic> artifact) {
  final name = (artifact['name'] as String? ?? '').toLowerCase();
  final dot = name.lastIndexOf('.');
  if (dot < 0) return false;
  return _artifactTextExtensions.contains(name.substring(dot));
}

String _artifactBaseName(Map<String, dynamic> artifact) {
  final name = artifact['name'] as String? ?? 'artifact';
  final slash = name.lastIndexOf('/');
  return slash < 0 ? name : name.substring(slash + 1);
}

/// Lists execution artifacts with inline preview and a save-to-Downloads action.
class _ArtifactList extends ConsumerStatefulWidget {
  const _ArtifactList({required this.artifacts});

  final List<Map<String, dynamic>> artifacts;

  @override
  ConsumerState<_ArtifactList> createState() => _ArtifactListState();
}

class _ArtifactListState extends ConsumerState<_ArtifactList> {
  final _saving = <String>{};

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '产物（${widget.artifacts.length}）',
          style: Theme.of(context).textTheme.labelLarge,
        ),
        const SizedBox(height: 4),
        for (final artifact in widget.artifacts) _row(context, artifact),
      ],
    );
  }

  Widget _row(BuildContext context, Map<String, dynamic> artifact) {
    final name = artifact['name'] as String? ?? '';
    final path = artifact['path'] as String? ?? '';
    final size = (artifact['size'] as num?)?.toInt() ?? 0;
    final text = _isTextArtifact(artifact);
    final saving = _saving.contains(path);
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        children: [
          Icon(
            text
                ? Icons.description_outlined
                : Icons.insert_drive_file_outlined,
            size: 18,
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 12),
                ),
                Text(
                  _formatArtifactSize(size),
                  style: TextStyle(
                    fontSize: 11,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          if (text)
            TextButton(
              onPressed: () => _preview(context, artifact),
              child: const Text('预览'),
            ),
          TextButton(
            onPressed: saving ? null : () => _save(context, artifact),
            child: Text(saving ? '保存中...' : '保存到下载目录'),
          ),
        ],
      ),
    );
  }

  void _preview(BuildContext context, Map<String, dynamic> artifact) {
    final content = artifact['content'] as String?;
    final body = content == null
        ? '文件过大，请保存到下载目录查看'
        : content.length > _artifactPreviewMaxChars
        ? '${content.substring(0, _artifactPreviewMaxChars)}\n\n（已截断，仅显示前 64KB）'
        : content;
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(artifact['name'] as String? ?? '预览'),
        content: SizedBox(
          width: double.maxFinite,
          child: SingleChildScrollView(
            child: SelectableText(
              body.isEmpty ? '（空文件）' : body,
              style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  Future<void> _save(
    BuildContext context,
    Map<String, dynamic> artifact,
  ) async {
    final path = artifact['path'] as String? ?? '';
    if (path.isEmpty || _saving.contains(path)) return;
    setState(() => _saving.add(path));
    final name = _artifactBaseName(artifact);
    try {
      final api = ref.read(authenticatedClientProvider);
      final response = await api.send(
        http.Request(
          'GET',
          Uri.parse(api.auth.baseUrl).resolve(
            '/api/v1/workflow/artifacts/download'
            '?path=${Uri.encodeQueryComponent(path)}',
          ),
        ),
      );
      if (response.statusCode != 200) {
        throw StateError('下载失败（HTTP ${response.statusCode}）');
      }
      final local = await ref.read(fileDownloadWriterProvider)(response, name);
      final saver = ref.read(downloadsSaverProvider);
      DownloadsSaveResult? saved;
      if (saver.isSupported) {
        try {
          saved = await saver.save(
            local,
            fileName: name,
            mimeType: artifact['mime'] as String? ?? 'application/octet-stream',
          );
        } catch (_) {
          saved = null;
        }
      }
      if (saved == null) {
        await ref.read(fileSharerProvider).share(local, subject: name);
      }
      if (!context.mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(
              saved == null
                  ? '下载完成，请选择要使用的应用'
                  : saved.overwritten
                  ? '已覆盖同名文件 Download/${saved.fileName}'
                  : '已保存到 Download/${saved.fileName}',
            ),
            duration: const Duration(seconds: 2),
          ),
        );
    } catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text('保存失败：$e')));
    } finally {
      if (mounted) setState(() => _saving.remove(path));
    }
  }
}

const _summaryLabels = <String, String>{
  'workflow_id': '工作流 ID',
  'total_nodes': '节点总数',
  'completed_nodes': '已完成节点',
  'pending_nodes': '待执行节点',
  'successful_nodes': '成功节点',
  'failed_nodes': '失败节点',
  'skipped_nodes': '跳过节点',
  'completion_rate': '完成率',
  'execution_order': '执行顺序',
};

/// The workflow summary is a fixed-shape object; render each field as a label
/// row instead of dumping the whole JSON body at the bottom of the page.
Widget _summaryView(Object? summary) {
  if (summary is! Map) {
    return SelectableText('$summary');
  }
  final data = Map<String, dynamic>.from(summary);
  final rows = <Widget>[];
  for (final entry in _summaryLabels.entries) {
    final value = data.remove(entry.key);
    // The header already shows the workflow id.
    if (value == null || entry.key == 'workflow_id') continue;
    final text = switch (entry.key) {
      'completion_rate' when value is num =>
        '${(value * 100).toStringAsFixed(1)}%',
      'execution_order' when value is List => value.join(' → '),
      _ => '$value',
    };
    rows.add(
      Padding(
        padding: const EdgeInsets.only(bottom: 4),
        child: Text(
          '${entry.value}：$text',
          style: const TextStyle(fontSize: 12),
        ),
      ),
    );
  }
  return Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      if (rows.isNotEmpty) ...rows,
      if (data.isNotEmpty) ...[
        if (rows.isNotEmpty) const SizedBox(height: 8),
        SelectableText(
          const JsonEncoder.withIndent('  ').convert(data),
          style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
        ),
      ],
      if (rows.isEmpty && data.isEmpty) const Text('无'),
    ],
  );
}

class WorkflowPage extends ConsumerStatefulWidget {
  const WorkflowPage({super.key});
  @override
  ConsumerState<WorkflowPage> createState() => _WorkflowPageState();
}

class _WorkflowPageState extends ConsumerState<WorkflowPage> {
  final input = TextEditingController();
  final timeout = TextEditingController(text: '1800');
  final form = GlobalKey<FormState>();
  final importController = TextEditingController();
  bool toolsBusy = false;
  // 成功结束由代码清空输入框时置真，避免 onUserInteraction 立刻把空值校验成
  // 红字；用户下一次真正输入时在 onChanged 里复位。
  bool _suppressValidation = false;
  // Bumped on account change so an in-flight history request does not open a
  // sheet over the next account.
  int _epoch = 0;
  WorkflowClient get client =>
      WorkflowClient(ref.read(authenticatedClientProvider));

  @override
  void initState() {
    super.initState();
    // Restore the last run before the first frame so a completed run is visible
    // immediately after an app restart instead of flashing "未开始".
    ref.read(workflowControllerProvider.notifier).restore();
  }

  void _resetAccount() {
    _epoch++;
    closeAccountOverlays(context);
    input.clear();
    timeout.text = '1800';
  }

  /// Writes the exported workflow JSON to a user-visible file. Android goes
  /// through MediaStore, desktop through the save-file picker.
  Future<void> _saveExport(Object? value) async {
    if (toolsBusy) return;
    final epoch = _epoch;
    setState(() => toolsBusy = true);
    final messenger = ScaffoldMessenger.of(context);
    try {
      final bytes = utf8.encode(
        const JsonEncoder.withIndent('  ').convert(value),
      );
      final name = 'workflow-${DateTime.now().millisecondsSinceEpoch}.json';
      final local = File('${Directory.systemTemp.path}/$name');
      await local.writeAsBytes(bytes, flush: true);
      final saver = ref.read(downloadsSaverProvider);
      DownloadsSaveResult? saved;
      if (saver.isSupported) {
        try {
          saved = await saver.save(
            local.path,
            fileName: name,
            mimeType: 'application/json',
          );
        } catch (_) {
          saved = null;
        }
      }
      if (saved == null) {
        final exported = await ref.read(fileExporterProvider).save(local.path);
        if (exported != null) {
          saved = DownloadsSaveResult(
            path: exported,
            fileName: exported.split(RegExp(r'[\\/]')).last,
          );
        }
      }
      if (!mounted || epoch != _epoch) return;
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(
              saved == null
                  ? '已取消保存'
                  : saved.overwritten
                  ? '已覆盖同名文件 ${saved.path}'
                  : '已保存到 ${saved.path}',
            ),
            duration: const Duration(seconds: 2),
          ),
        );
    } catch (e) {
      if (!mounted || epoch != _epoch) return;
      messenger.showSnackBar(SnackBar(content: Text('保存失败：$e')));
    } finally {
      if (mounted) setState(() => toolsBusy = false);
    }
  }

  @override
  void dispose() {
    input.dispose();
    timeout.dispose();
    importController.dispose();
    super.dispose();
  }

  Future<void> importWorkflow() async {
    importController.clear();
    final epoch = _epoch;
    final result = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (_) => _ImportWorkflowDialog(
        controller: importController,
        onImport: (graph) => client.importWorkflow(graph),
      ),
    );
    if (result == null || !mounted || epoch != _epoch) return;
    setState(
      () =>
          input.text = '${result['requirement'] ?? result['name'] ?? '已导入工作流'}',
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(
      authControllerProvider.select((s) => s.session?.accessTokenRef),
      (_, __) => _resetAccount(),
    );
    ref.listen(apiBaseUrlProvider, (_, __) => _resetAccount());
    ref.listen(workflowControllerProvider, (previous, next) {
      // Only a terminal run consumes the requirement. A local disconnect also
      // drops `active`, but the user still needs the text to recover or retry,
      // so keep the description unless the workflow actually finished.
      final finished =
          next.snapshot.terminal && next.snapshot.status != 'disconnected';
      if (previous != null && previous.active && !next.active && finished) {
        // 程序性清空后，onUserInteraction 会因为用户之前的输入状态重跑校验，
        // 在一轮成功结束后挂上「请输入任务描述」红字，和「已完成」自相矛盾。
        // 清空时临时关闭自动校验，等用户下次真正输入时再恢复。
        setState(() {
          _suppressValidation = true;
          input.clear();
        });
      }
    });
    final state = ref.watch(workflowControllerProvider);
    final controller = ref.read(workflowControllerProvider.notifier);
    final snapshot = state.snapshot;
    return ShellScaffold(
      title: '工作流执行',
      actions: [
        IconButton(
          tooltip: '查看工作流历史',
          onPressed: toolsBusy
              ? null
              : () async {
                  final epoch = _epoch;
                  setState(() => toolsBusy = true);
                  try {
                    final items = await client.history();
                    if (!context.mounted || epoch != _epoch) return;
                    showModalBottomSheet<void>(
                      context: context,
                      builder: (_) => _WorkflowHistorySheet(
                        items: items,
                        onDelete: client.deleteHistory,
                      ),
                    );
                  } catch (e) {
                    if (mounted && epoch == _epoch)
                      ScaffoldMessenger.of(context)
                          .showSnackBar(SnackBar(content: Text('历史读取失败：$e')));
                  } finally {
                    if (mounted) setState(() => toolsBusy = false);
                  }
                },
          icon: const Icon(Icons.history),
        ),
      ],
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 960),
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              const Text('输入任务后立即执行。离开页面会断开本地连接，已完成状态会保留至少 24 小时。'),
              if (state.restoredAt != null)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Card(
                    color: Theme.of(context)
                        .colorScheme
                        .surfaceContainerHighest,
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: Row(
                        children: [
                          const Icon(Icons.history, size: 18),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              '上次运行 · 已恢复自本地缓存 · '
                              '${_formatRestoredAt(state.restoredAt!)}',
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              Form(
                key: form,
                // 提交后用户继续输入时应即时清掉「请输入任务描述」等红字，
                // 否则错误提示会一直挂在输入框下方。
                autovalidateMode: _suppressValidation
                    ? AutovalidateMode.disabled
                    : AutovalidateMode.onUserInteraction,
                child: Column(
                  children: [
                    TextFormField(
                      key: const Key('workflowInput'),
                      controller: input,
                      minLines: 3,
                      maxLines: 6,
                      enabled: !state.active && !state.refreshing,
                      decoration: const InputDecoration(labelText: '任务描述'),
                      onChanged: (_) {
                        // 始终重建：既复位「程序性清空」抑制，也让「执行工作流」
                        // 按钮的空态灰显随输入实时更新。
                        setState(() => _suppressValidation = false);
                        form.currentState?.validate();
                      },
                      validator: (s) =>
                          s == null || s.trim().isEmpty ? '请输入任务描述' : null,
                    ),
                    const SizedBox(height: 12),
                    TextFormField(
                      controller: timeout,
                      enabled: !state.active && !state.refreshing,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(labelText: '超时（秒）'),
                      validator: (s) {
                        final n = int.tryParse(s ?? '');
                        return n == null || n < 60 || n > 3600
                            ? '请输入 60 至 3600'
                            : null;
                      },
                    ),
                  ],
                ),
              ),
              Wrap(
                spacing: 12,
                children: [
                  Opacity(
                    // 空态置灰与工作台「开始」一致：仍可点击，点击后由校验
                    // 给出「请输入任务描述」。
                    opacity: input.text.trim().isEmpty && !state.active
                        ? 0.5
                        : 1,
                    child: FilledButton(
                      key: const Key('workflowExecute'),
                      onPressed: state.active || state.refreshing
                          ? null
                          : () {
                              if (form.currentState!.validate()) {
                                // 提交后输入框会被禁用，若焦点仍停在某个字段上会
                                // 顺移到下一个可聚焦字段（超时秒输入框）并弹出
                                // 数字键盘遮挡状态区，这里先主动收起焦点。
                                FocusScope.of(context).unfocus();
                                controller.execute(
                                  input.text,
                                  timeout: int.parse(timeout.text),
                                );
                              }
                            },
                      child: const Text('执行工作流'),
                    ),
                  ),
                  OutlinedButton(
                    onPressed: state.active || state.refreshing
                        ? null
                        : importWorkflow,
                    child: const Text('导入工作流'),
                  ),
                  if (state.active)
                    OutlinedButton(
                      onPressed: controller.disconnect,
                      child: const Text('断开本地连接'),
                    ),
                  // A disconnected graph always offers a status query entry so
                  // the "可查询状态" copy is backed by a button. Without a
                  // workflow id the entry stays visible but disabled.
                  if (snapshot.id != null || snapshot.status == 'disconnected')
                    OutlinedButton(
                      onPressed:
                          state.active ||
                              state.refreshing ||
                              snapshot.id == null
                          ? null
                          : controller.refresh,
                      child: Text(state.refreshing ? '查询中' : '查询状态'),
                    ),
                  // A dropped subscription must offer a recovery entry: query
                  // the server and re-attach when the run is still executing.
                  if (snapshot.status == 'disconnected')
                    OutlinedButton(
                      onPressed: state.active || state.refreshing
                          ? null
                          : () {
                              if (snapshot.id == null) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(
                                    content: Text('暂无工作流 ID，无法恢复，请重新执行'),
                                  ),
                                );
                                return;
                              }
                              controller.recover();
                            },
                      child: const Text('恢复'),
                    ),
                  // A failed run keeps the original input so the user can
                  // retry without retyping the request.
                  if (snapshot.status == 'failed' &&
                      controller.lastInput.trim().isNotEmpty)
                    OutlinedButton(
                      onPressed: state.active || state.refreshing
                          ? null
                          : () => controller.execute(
                              controller.lastInput,
                              timeout: int.tryParse(timeout.text) ?? 1800,
                            ),
                      child: const Text('重试'),
                    ),
                  if (snapshot.id != null)
                    OutlinedButton(
                      onPressed: toolsBusy
                          ? null
                          : () async {
                              final epoch = _epoch;
                              final messenger = ScaffoldMessenger.of(context);
                              setState(() => toolsBusy = true);
                              try {
                                final value = await client.exportWorkflow(
                                  snapshot.id!,
                                );
                                if (!context.mounted || epoch != _epoch) return;
                                showDialog<void>(
                                  context: context,
                                  builder: (dialogContext) => AlertDialog(
                                    title: const Text('工作流导出'),
                                    content: SelectableText(
                                      const JsonEncoder.withIndent('  ')
                                          .convert(value),
                                    ),
                                    actions: [
                                      TextButton(
                                        key: const Key(
                                          'workflowExportSaveButton',
                                        ),
                                        onPressed: () => _saveExport(value),
                                        child: const Text('保存到文件'),
                                      ),
                                      TextButton(
                                        onPressed: () =>
                                            Navigator.pop(dialogContext),
                                        child: const Text('关闭'),
                                      ),
                                    ],
                                  ),
                                );
                              } catch (e) {
                                if (!context.mounted || epoch != _epoch) return;
                                messenger.showSnackBar(
                                  SnackBar(content: Text('导出失败：$e')),
                                );
                              } finally {
                                if (mounted) setState(() => toolsBusy = false);
                              }
                            },
                      child: const Text('导出工作流'),
                    ),
                ],
              ),
              if (state.active) const LinearProgressIndicator(),
              Text('状态：${workflowStatusLabel(snapshot.status)}'),
              if (snapshot.id != null) SelectableText('工作流 ID：${snapshot.id}'),
              if (state.error != null)
                Text(
                  state.error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              if (snapshot.nodes.isNotEmpty)
                Text(
                  '任务图：${snapshot.nodes.where((n) => ['completed', 'failed', 'skipped', 'cancelled'].contains(n.status)).length}/${snapshot.nodes.length} 已结束',
                ),
              for (final node in snapshot.nodes)
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '${node.id} · ${node.type} · ${workflowStatusLabel(node.status)}',
                        ),
                        Text(
                          '依赖：${node.dependencies.isEmpty ? '无' : node.dependencies.join(', ')}',
                        ),
                        ExpansionTile(
                          title: const Text('任务输入'),
                          children: [
                            Padding(
                              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                              child: _nodeDataView(node.params),
                            ),
                          ],
                        ),
                        if (node.result != null) ...[
                          const SizedBox(height: 8),
                          _ResultPanel(
                            title: '执行结果',
                            copyText: _resultCopyText(node.result),
                            child: _nodeResultView(node.result),
                          ),
                        ],
                        if (node.error != null)
                          Padding(
                            padding: const EdgeInsets.only(top: 8),
                            child: Text(
                              '节点执行失败：${node.error}',
                              style: TextStyle(
                                color: Theme.of(context).colorScheme.error,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              if (snapshot.summary != null) ...[
                const SizedBox(height: 8),
                _ResultPanel(
                  title: '结果摘要',
                  copyText: _resultCopyText(snapshot.summary),
                  maxHeight: 240,
                  child: _summaryView(snapshot.summary),
                ),
              ],
              ExpansionTile(
                title: Text('进度事件（${state.events.length}）'),
                children: state.events
                    .map(
                      (event) => ExpansionTile(
                        title: Row(
                          children: [
                            Text(
                              event.timeLabel,
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                            const SizedBox(width: 8),
                            Expanded(child: Text(event.label)),
                          ],
                        ),
                        childrenPadding: const EdgeInsets.fromLTRB(
                          16,
                          0,
                          16,
                          12,
                        ),
                        children: [
                          SelectableText(
                            const JsonEncoder.withIndent('  ')
                                .convert(event.payload),
                          ),
                        ],
                      ),
                    )
                    .toList(),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _WorkflowHistorySheet extends StatefulWidget {
  const _WorkflowHistorySheet({required this.items, required this.onDelete});

  final List<Map<String, dynamic>> items;
  final Future<void> Function(String id) onDelete;

  @override
  State<_WorkflowHistorySheet> createState() => _WorkflowHistorySheetState();
}

class _WorkflowHistorySheetState extends State<_WorkflowHistorySheet> {
  bool deleting = false;

  Future<void> delete(String id) async {
    if (deleting || id.isEmpty) return;
    setState(() => deleting = true);
    try {
      await widget.onDelete(id);
      if (mounted) Navigator.of(context).pop();
    } catch (e) {
      if (!mounted) return;
      setState(() => deleting = false);
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('删除失败：$e')));
    }
  }

  @override
  Widget build(BuildContext context) => ListView(
    children: [
      if (widget.items.isEmpty)
        const ListTile(dense: true, title: Text('暂无工作流历史')),
      for (final item in widget.items)
        ListTile(
          title: Text('${item['name'] ?? item['workflow_id'] ?? '工作流'}'),
          subtitle: Text(workflowStatusLabel('${item['status'] ?? ''}')),
          onTap: () {
            final id = '${item['workflow_id'] ?? item['id'] ?? ''}';
            if (id.isEmpty) return;
            Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => WorkflowHistoryDetailPage(workflowId: id),
              ),
            );
          },
          trailing: IconButton(
            tooltip: '删除历史',
            icon: const Icon(Icons.delete_outline),
            onPressed: deleting
                ? null
                : () => delete('${item['workflow_id'] ?? item['id'] ?? ''}'),
          ),
        ),
    ],
  );
}

/// Read-only view of one stored workflow run: status, request, node results and
/// the final summary. Opened from the history sheet so a completed run can be
/// inspected instead of only deleted.
class WorkflowHistoryDetailPage extends ConsumerStatefulWidget {
  const WorkflowHistoryDetailPage({super.key, required this.workflowId});

  final String workflowId;

  @override
  ConsumerState<WorkflowHistoryDetailPage> createState() =>
      _WorkflowHistoryDetailPageState();
}

class _WorkflowHistoryDetailPageState
    extends ConsumerState<WorkflowHistoryDetailPage> {
  Map<String, dynamic>? detail;
  Object? error;
  bool loading = true;

  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() async {
    setState(() {
      loading = true;
      error = null;
    });
    try {
      final client = WorkflowClient(ref.read(authenticatedClientProvider));
      final value = await client.historyDetail(widget.workflowId);
      if (!mounted) return;
      setState(() {
        detail = value;
        loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        error = e;
        loading = false;
      });
    }
  }

  List<WorkflowNode> get nodes {
    final graph = detail?['task_graph'];
    if (graph is! Map) return const [];
    final raw = graph['nodes'];
    if (raw is! List) return const [];
    return raw
        .whereType<Map>()
        .map((e) => WorkflowNode.fromJson(Map<String, dynamic>.from(e)))
        .toList();
  }

  Object? get summary {
    final raw = detail?['result_summary'];
    if (raw is String && raw.trim().isNotEmpty) {
      try {
        return jsonDecode(raw);
      } catch (_) {
        return raw;
      }
    }
    return raw;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text('工作流 ${widget.workflowId}')),
      body: loading
          ? const Center(child: CircularProgressIndicator())
          : error != null
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text('历史读取失败：$error'),
                    const SizedBox(height: 12),
                    OutlinedButton(onPressed: load, child: const Text('重试')),
                  ],
                ),
              ),
            )
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                Text('状态：${workflowStatusLabel('${detail?['status'] ?? ''}')}'),
                if (detail?['request'] is String)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text('任务描述：${detail!['request']}'),
                  ),
                if (detail?['error_message'] is String &&
                    (detail!['error_message'] as String).trim().isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(
                      '错误：${detail!['error_message']}',
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ),
                const SizedBox(height: 12),
                Text('节点', style: Theme.of(context).textTheme.labelLarge),
                for (final node in nodes)
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '${node.id} · ${node.type} · ${workflowStatusLabel(node.status)}',
                          ),
                          if (node.result != null) ...[
                            const SizedBox(height: 4),
                            _nodeResultView(node.result),
                          ],
                          if (node.error != null)
                            Padding(
                              padding: const EdgeInsets.only(top: 8),
                              child: Text(
                                '节点执行失败：${node.error}',
                                style: TextStyle(
                                  color: Theme.of(context).colorScheme.error,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                if (summary != null) ...[
                  const SizedBox(height: 12),
                  Text('结果摘要', style: Theme.of(context).textTheme.labelLarge),
                  const SizedBox(height: 4),
                  _summaryView(summary),
                ],
              ],
            ),
    );
  }
}

/// 导入弹窗先校验 JSON，失败时保留弹窗和用户输入。
class _ImportWorkflowDialog extends StatefulWidget {
  const _ImportWorkflowDialog({
    required this.controller,
    required this.onImport,
  });

  final TextEditingController controller;
  final Future<Map<String, dynamic>> Function(Map<String, dynamic>) onImport;

  @override
  State<_ImportWorkflowDialog> createState() => _ImportWorkflowDialogState();
}

class _ImportWorkflowDialogState extends State<_ImportWorkflowDialog> {
  String? error;
  String? hint;
  bool busy = false;

  void _fail(String message, [String? detail]) {
    setState(() {
      error = message;
      hint = detail;
    });
  }

  Future<void> submit() async {
    if (busy) return;
    final raw = widget.controller.text.trim();
    if (raw.isEmpty) {
      _fail('请输入工作流 JSON');
      return;
    }
    late final Map<String, dynamic> graph;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) {
        _fail('工作流必须是 JSON 对象');
        return;
      }
      graph = Map<String, dynamic>.from(decoded);
    } on FormatException {
      _fail('JSON 格式错误', '请检查括号、引号和逗号');
      return;
    }

    setState(() {
      busy = true;
      error = null;
      hint = null;
    });
    try {
      final result = await widget.onImport(graph);
      if (mounted) Navigator.pop(context, result);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        busy = false;
        error = '导入失败';
        hint = '$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('导入工作流 JSON'),
      content: SizedBox(
        width: 520,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: widget.controller,
                minLines: 8,
                maxLines: 14,
                enabled: !busy,
                onChanged: (_) {
                  if (error != null || hint != null) {
                    setState(() {
                      error = null;
                      hint = null;
                    });
                  }
                },
                // 之前用 {"nodes":[]} 当占位符，浅灰文字看起来像已经填了合法
                // JSON，点导入却报「请输入工作流 JSON」。改为说明性标签，
                // 让空输入框保持明确的空态。
                decoration: const InputDecoration(
                  labelText: '工作流 JSON',
                  helperText: '粘贴包含 nodes 的 JSON 对象',
                ),
              ),
              if (error != null)
                DialogErrorNotice(message: error!, detail: hint),
              if (busy)
                const Padding(
                  padding: EdgeInsets.only(top: 12),
                  child: LinearProgressIndicator(),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: busy ? null : () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: busy ? null : submit,
          child: Text(busy ? '导入中…' : '导入'),
        ),
      ],
    );
  }
}
