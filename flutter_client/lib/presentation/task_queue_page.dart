// ignore_for_file: curly_braces_in_flow_control_structures
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../application/active_capability.dart';
import '../application/auth_controller.dart';
import '../infrastructure/task/task_client.dart';
import '../utils/server_time.dart';
import 'account_overlays.dart';
import 'agent_history_page.dart';
import 'shell_scaffold.dart';

class TaskQueuePage extends ConsumerStatefulWidget {
  const TaskQueuePage({super.key});
  @override
  ConsumerState<TaskQueuePage> createState() => _TaskQueuePageState();
}

class _TaskQueuePageState extends ConsumerState<TaskQueuePage> {
  List<Map<String, dynamic>> items = const [];
  // 服务端报告的任务总数。列表只显示首页时，用它暴露「已加载/总数」差异，
  // 避免用户以为滚动到底就是全部任务。
  int total = 0;
  bool loading = true;
  bool refreshing = false;
  bool busy = false;
  String? error;
  // Bumped whenever the account context changes so a response that arrives
  // after the switch cannot write into the new account's page state.
  int _epoch = 0;
  // Monotonic request id: only the newest list request may write state or
  // clear the loading flag, otherwise a slow earlier response can overwrite a
  // newer list and leave the page stuck in loading.
  int _loadSeq = 0;
  // 记录上一次的激活能力，用于判断本次是「切回任务页」还是首次进入。
  String? _lastActive;
  TaskClient get client => TaskClient(ref.read(authenticatedClientProvider));
  @override
  void initState() {
    super.initState();
    _lastActive = ref.read(activeCapabilityProvider);
    Future.microtask(load);
  }

  Future<void> load() async {
    if (!mounted) return;
    final epoch = _epoch;
    final seq = ++_loadSeq;
    // 已有内容时保留列表，只在顶部显示进度条。刷新把整页换成转圈会让
    // 用户误以为列表被替换成旧数据，也让长列表的滚动位置丢失。
    setState(() {
      if (items.isEmpty) {
        loading = true;
      } else {
        refreshing = true;
      }
    });
    try {
      final result = await client.list();
      if (!mounted || epoch != _epoch || seq != _loadSeq) return;
      setState(() {
        items = result.tasks;
        total = result.total;
        error = null;
      });
    } catch (e) {
      if (!mounted || epoch != _epoch || seq != _loadSeq) return;
      setState(() {
        error = '$e';
      });
    } finally {
      // 无论成功、失败还是被更新的请求/账号切换超越，最新一次请求结束都
      // 必须复位 loading。否则请求在 epoch 变化时提前 return，会让刷新按钮
      // 永久禁用，用户只能重启应用才能看到新任务。
      if (mounted && seq == _loadSeq) {
        setState(() {
          loading = false;
          refreshing = false;
        });
      }
    }
  }

  void _resetAccount() {
    _epoch++;
    closeAccountOverlays(context);
    setState(() {
      items = const [];
      total = 0;
      error = null;
      busy = false;
    });
    load();
  }

  Future<void> action(Future<void> Function() call) async {
    if (busy || loading || !mounted) return;
    final epoch = _epoch;
    setState(() => busy = true);
    try {
      await call();
      if (epoch != _epoch) return;
      await load();
    } catch (e) {
      if (mounted && epoch == _epoch)
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('$e')));
    } finally {
      if (mounted && epoch == _epoch) setState(() => busy = false);
    }
  }

  Future<void> showEvents(Map<String, dynamic> task) async {
    if (busy || loading || !mounted) return;
    final id = '${task['task_id'] ?? ''}';
    final epoch = _epoch;
    setState(() => busy = true);
    try {
      final events = await client.events(id);
      if (!mounted || epoch != _epoch) return;
      final timeline = _buildTimeline(events, task);
      showModalBottomSheet<void>(
        context: context,
        builder: (sheetContext) => SafeArea(
          child: SizedBox(
            height: 420,
            child: Column(
              children: [
                ListTile(
                  title: const Text('任务记录'),
                  trailing: IconButton(
                    tooltip: '关闭',
                    onPressed: () => Navigator.pop(sheetContext),
                    icon: const Icon(Icons.close),
                  ),
                ),
                const Divider(height: 1),
                Expanded(
                  child: timeline.isEmpty
                      ? const Center(child: Text('暂无事件'))
                      : ListView.separated(
                          key: const ValueKey('taskTimeline'),
                          padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
                          itemCount: timeline.length,
                          separatorBuilder: (_, __) =>
                              const SizedBox(height: 16),
                          itemBuilder: (_, index) {
                            final entry = timeline[index];
                            return Row(
                              key: ValueKey('taskEvent_${entry.key}'),
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                SizedBox(
                                  width: 44,
                                  child: Text(
                                    entry.time,
                                    style: Theme.of(
                                      context,
                                    ).textTheme.bodySmall,
                                  ),
                                ),
                                Padding(
                                  padding: const EdgeInsets.only(top: 4),
                                  child: Container(
                                    width: 8,
                                    height: 8,
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      color: entry.failed
                                          ? Theme.of(context).colorScheme.error
                                          : Theme.of(
                                              context,
                                            ).colorScheme.primary,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        entry.title,
                                        style: Theme.of(
                                          context,
                                        ).textTheme.bodyMedium,
                                      ),
                                      if (entry.detail != null)
                                        Padding(
                                          padding: const EdgeInsets.only(
                                            top: 2,
                                          ),
                                          child: Text(
                                            entry.detail!,
                                            style: Theme.of(
                                              context,
                                            ).textTheme.bodySmall,
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                              ],
                            );
                          },
                        ),
                ),
              ],
            ),
          ),
        ),
      );
    } catch (e) {
      if (mounted && epoch == _epoch)
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('事件读取失败：$e')));
    } finally {
      if (mounted && epoch == _epoch) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(
      authControllerProvider.select((s) => s.session?.username),
      (_, __) => _resetAccount(),
    );
    ref.listen(apiBaseUrlProvider, (_, __) => _resetAccount());
    ref.listen(activeCapabilityProvider, (_, next) {
      final previous = _lastActive;
      _lastActive = next;
      // 只在「其他页 → 任务页」的切换时刷新。
      if (next != 'tasks' || previous == 'tasks') return;
      // 任务页常驻 IndexedStack，切回时不会重建；重新可见时重拉，避免
      // 只能重启应用才能看到新任务。即使上一次请求仍显示 loading 也要
      // 重新发起：`_loadSeq` 会让旧响应失效，最新请求负责收尾。
      load();
    });
    final hasItems = items.isNotEmpty;
    final body = loading && !hasItems
        ? const _QueuePlaceholder(
            icon: Icons.hourglass_top,
            title: '正在加载任务…',
            showSpinner: true,
          )
        : error != null && !hasItems
        ? _QueuePlaceholder(
            icon: Icons.cloud_off,
            title: '任务列表加载失败',
            detail: error!,
            action: TextButton(
              key: const Key('taskQueueInitialRetryButton'),
              onPressed: load,
              child: const Text('重试'),
            ),
          )
        : !hasItems
        ? const _QueuePlaceholder(
            icon: Icons.inbox_outlined,
            title: '暂无任务',
            detail: '在 Agent 工作台、PPT 或工作流提交任务后会显示在这里。',
          )
        : _taskList();
    return ShellScaffold(
      title: '任务队列',
      actions: [
        IconButton(
          tooltip: '刷新任务列表',
          onPressed: busy ? null : load,
          icon: const Icon(Icons.refresh),
        ),
      ],
      body: Column(
        children: [
          if (refreshing) const LinearProgressIndicator(minHeight: 2),
          if (error != null && hasItems)
            Material(
              color: Theme.of(context).colorScheme.errorContainer,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 6,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '刷新失败：$error',
                        style: TextStyle(
                          color: Theme.of(
                            context,
                          ).colorScheme.onErrorContainer,
                          fontSize: 12,
                        ),
                      ),
                    ),
                    TextButton(onPressed: load, child: const Text('重试')),
                  ],
                ),
              ),
            ),
          Expanded(child: body),
        ],
      ),
    );
  }

  Widget _taskList() {
    final grouped = <String, List<Map<String, dynamic>>>{};
    for (final task in items) {
      grouped.putIfAbsent(_taskGroup(task['task_type']), () => []).add(task);
    }
    return RefreshIndicator(
      onRefresh: load,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.all(12),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 0, 4, 4),
            child: Text(
              '已加载 ${items.length} / 共 $total 条',
              key: const ValueKey('taskQueueLoadedCount'),
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
          for (final group in _taskGroupOrder)
            if (grouped[group] != null) ...[
              // 分区标题高于卡片标题一级，让「智能体任务 / 内容生成」成为
              // 明显的分组，而不是和每张任务卡看起来同级。
              Padding(
                key: ValueKey('taskGroup_$group'),
                padding: const EdgeInsets.fromLTRB(4, 18, 4, 8),
                child: Row(
                  children: [
                    Container(
                      width: 3,
                      height: 16,
                      decoration: BoxDecoration(
                        color: Theme.of(context).colorScheme.primary,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      // 数量与分区名保持同一段文本，避免卡片标题等于
                      // 「智能体任务」时与分区标题混淆。
                      '$group · ${grouped[group]!.length}',
                      style: Theme.of(context).textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
              for (final task in grouped[group]!) _taskCard(task),
            ],
        ],
      ),
    );
  }

  Widget _taskCard(Map<String, dynamic> task) {
    final status = _normalizeStatus(task['status']);
    final id = '${task['task_id'] ?? ''}';
    final typeLabel = _taskTypeLabel(task['task_type']);
    final canCancel = ['pending', 'running', 'retrying'].contains(status);
    final canRetry = status == 'failed';
    final summary = _taskSummary(task, status);
    final statusLine = _taskStatusLine(status, summary);
    final progress = _taskProgress(task, status);
    return Card(
      key: ValueKey('taskCard_$id'),
      // ListTile fixes its height for one/three lines and either clips a
      // two-line title or squeezes the subtitle. A plain padded row lets the
      // description wrap naturally while the actions stay vertically centred.
      child: InkWell(
        onTap: busy ? null : () => _openTask(task),
        borderRadius: BorderRadius.circular(16),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 4, 12),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _taskTitle(task),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                    const SizedBox(height: 4),
                    // 允许两行：1.3 倍字号下「类型 · 状态」需要更多空间，
                    // 单行会把关键信息裁掉。
                    Text(
                      '$typeLabel · $statusLine',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodyMedium,
                    ),
                    const SizedBox(height: 4),
                    // 时间和任务 ID 分列：时间靠左、ID 靠右并用等宽字体，避免
                    // 「12-06 10:00 · #abc123」挤成一段难扫读的混合字符串。
                    _TaskMetaLine(
                      time: _formatDateTime(task['created_at']),
                      shortId: '#${_shortId(id)}',
                    ),
                    if (progress != null) ...[
                      const SizedBox(height: 2),
                      Text(
                        progress,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ],
                  ],
                ),
              ),
              Wrap(
                children: [
                  IconButton(
                    tooltip: '查看事件',
                    onPressed: busy ? null : () => showEvents(task),
                    icon: const Icon(Icons.list_alt),
                  ),
                  if (canCancel)
                    IconButton(
                      tooltip: '取消',
                      onPressed: busy
                          ? null
                          : () => action(() => client.cancel(id)),
                      icon: const Icon(Icons.stop),
                    ),
                  if (canRetry)
                    IconButton(
                      tooltip: '重试',
                      onPressed: busy
                          ? null
                          : () => action(() => client.retry(id)),
                      icon: const Icon(Icons.refresh),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _openTask(Map<String, dynamic> task) {
    final id = '${task['task_id'] ?? ''}';
    if ('${task['task_type'] ?? ''}'.trim().toLowerCase() == 'agent_graph') {
      // 智能体任务的 task_id 就是对应会话的 session_id。
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => AgentSessionDetailPage(id: id),
        ),
      );
      return;
    }
    showEvents(task);
  }
}

/// 时间与短 ID 的元信息行。时间保持单行不折行，空间不足时优先截断右侧
/// 短 ID，避免 1.3 倍字号下把时间拆成两行。
class _TaskMetaLine extends StatelessWidget {
  const _TaskMetaLine({required this.time, required this.shortId});

  final String time;
  final String shortId;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      children: [
        Text(time, style: theme.textTheme.bodySmall),
        const SizedBox(width: 12),
        Expanded(
          child: Text(
            shortId,
            textAlign: TextAlign.end,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall?.copyWith(
              fontFamily: 'monospace',
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      ],
    );
  }
}

class _TimelineEntry {
  const _TimelineEntry({
    required this.key,
    required this.time,
    required this.title,
    this.detail,
    this.failed = false,
  });

  final int key;
  final String time;
  final String title;
  final String? detail;
  final bool failed;
}

String? _timelineTerminalKind(String title) {
  switch (title) {
    case '生成完成':
      return 'success';
    case '任务失败':
      return 'failed';
    case '任务已取消':
      return 'cancelled';
    default:
      return null;
  }
}

String _normalizeStatus(Object? raw) {
  final status = raw?.toString().trim().toLowerCase() ?? '';
  if (status == 'success' || status == 'completed') return 'success';
  if (status == 'failed' || status == 'failure' || status == 'error') {
    return 'failed';
  }
  if (status == 'cancelled' || status == 'revoked') return 'cancelled';
  if (status == 'retrying' || status == 'retry') return 'retrying';
  if (status == 'running' || status == 'started') return 'running';
  if (status == 'pending' || status == 'received') return 'pending';
  return status.isEmpty ? 'unknown' : status;
}

String _statusLabel(String status) {
  switch (status) {
    case 'pending':
      return '等待中';
    case 'running':
      return '执行中';
    case 'retrying':
      return '重试中';
    case 'success':
      return '已完成';
    case 'failed':
      return '失败';
    case 'cancelled':
      return '已取消';
    default:
      return '未知状态';
  }
}

String _taskStatusLine(String status, String? summary) {
  final label = _statusLabel(status);
  if (summary == null || summary.isEmpty) return label;
  // 后端摘要里的「，生成 N 个文件」在任务卡副标题里换成间隔号并省略
  // 动词，缩短文案，避免「生成 3 个文件」在「文/件」之间折行。
  final compact = summary
      .replaceAll('，生成 ', ' · ')
      .replaceAll('，已生成 ', ' · ');
  if (compact.contains(label)) return compact;
  return '$label · $compact';
}

String _taskTypeLabel(Object? raw) {
  final type = raw?.toString().trim().toLowerCase() ?? '';
  switch (type) {
    case 'ppt':
    case 'ppt_generate':
    case 'ppt_generation':
      return 'PPT 生成';
    case 'ppt_update':
      return 'PPT 修改';
    case 'project_generate':
      return '项目生成';
    case 'code_generate':
    case 'generate':
      return '代码生成';
    case 'modify_with_test':
      return '修改并测试';
    case 'workflow':
      return '工作流';
    case 'agent_graph':
      return '智能体任务';
    case 'image_generation':
      return '图片生成';
    case 'file_process':
      return '文件处理';
    case 'analyze':
      return '分析任务';
    default:
      return type.isEmpty ? '任务' : '其他任务';
  }
}

const _taskGroupOrder = ['智能体任务', '内容生成', '代码生成', '工作流', '其他任务'];

String _taskGroup(Object? raw) {
  final type = raw?.toString().trim().toLowerCase() ?? '';
  if (type == 'agent_graph') return '智能体任务';
  if (type.contains('ppt')) return '内容生成';
  if (type == 'image_generation') return '内容生成';
  if (type == 'workflow') return '工作流';
  if (type == 'project_generate' ||
      type == 'code_generate' ||
      type == 'generate' ||
      type == 'modify_with_test') {
    return '代码生成';
  }
  return '其他任务';
}

String? _taskSummary(Map<String, dynamic> task, String status) {
  if (status == 'pending' || status == 'running' || status == 'retrying') {
    return null;
  }
  final result = _asMap(task['result']);
  final source = _text(result['source_file']);
  final filename = _text(result['filename']);
  if (source != null) return '来源：$source';
  if (status == 'success' && filename != null) {
    return '产出：${_displayFilename(filename)}';
  }
  if (status == 'cancelled') return '任务已取消，未生成结果';
  final error = _text(task['error_message']);
  if (status == 'failed' && error != null) return '原因：${_oneLine(error)}';
  final message = _text(task['progress_message']);
  if (message != null) return _oneLine(message);
  return _statusLabel(status);
}

String? _taskProgress(Map<String, dynamic> task, String status) {
  if (status != 'pending' && status != 'running' && status != 'retrying') {
    return null;
  }
  final message = _text(task['progress_message']);
  final progress = _intValue(task['progress']) ?? 0;
  if (message == null) return '进度 $progress%';
  if (message.contains('$progress%')) return message;
  return '${_oneLine(message)} · $progress%';
}

String _displayFilename(String filename) {
  final dot = filename.lastIndexOf('.');
  final extension = dot > 0 ? filename.substring(dot) : '';
  final stem = dot > 0 ? filename.substring(0, dot) : filename;
  if (RegExp(
    r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
  ).hasMatch(stem)) {
    return '演示文稿$extension';
  }
  return filename;
}

String _taskTitle(Map<String, dynamic> task) {
  final description = _text(task['description']);
  if (description != null) {
    // 交给卡片的两行布局自然省略，避免在这里按 20 个字符硬切。
    return _oneLine(description);
  }
  return _taskTypeLabel(task['task_type']);
}

class _QueuePlaceholder extends StatelessWidget {
  const _QueuePlaceholder({
    required this.icon,
    required this.title,
    this.detail,
    this.action,
    this.showSpinner = false,
  });

  final IconData icon;
  final String title;
  final String? detail;
  final Widget? action;
  final bool showSpinner;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (showSpinner)
              const SizedBox(
                width: 24,
                height: 24,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            else
              Icon(icon, size: 40, color: colors.onSurfaceVariant),
            const SizedBox(height: 12),
            Text(title, style: Theme.of(context).textTheme.titleSmall),
            if (detail != null) ...[
              const SizedBox(height: 6),
              Text(
                detail!,
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
            if (action != null) ...[const SizedBox(height: 8), action!],
          ],
        ),
      ),
    );
  }
}

List<_TimelineEntry> _buildTimeline(
  List<Map<String, dynamic>> events,
  Map<String, dynamic> task,
) {
  final entries = <_TimelineEntry>[];
  final seen = <String>{};
  var syntheticKey = 0;
  final taskStatus = _normalizeStatus(task['status']);

  void add({
    required String title,
    String? detail,
    Object? at,
    bool failed = false,
    int? key,
  }) {
    entries.add(
      _TimelineEntry(
        key: key ?? --syntheticKey,
        time: _formatClock(at),
        title: _oneLine(title),
        detail: detail == null ? null : _oneLine(detail),
        failed: failed,
      ),
    );
  }

  // 任务行本身记录了创建/开始/重试/完成时间，事件表只有增量事件；
  // 两者合并后，任务记录面板才能看到完整生命周期。
  if (_text(task['created_at']) != null) {
    add(
      title: '任务创建',
      detail: _taskTypeLabel(task['task_type']),
      at: task['created_at'],
    );
  }
  if (_text(task['started_at']) != null) {
    add(title: '开始执行', at: task['started_at']);
  }
  final retryCount = _intValue(task['retry_count']) ?? 0;
  if (retryCount > 0) {
    add(
      title: '重试 $retryCount 次',
      at: task['started_at'] ?? task['created_at'],
    );
  }

  for (var index = 0; index < events.length; index++) {
    final event = events[index];
    final payload = _asMap(event['payload']);
    final status = _normalizeStatus(event['status']);
    final type = '${event['event_type'] ?? ''}'.toLowerCase();
    final nestedResult = _asMap(payload['result']);
    final result = nestedResult.isEmpty ? payload : nestedResult;
    final message =
        _text(payload['message']) ?? _text(payload['progress_message']);
    final error =
        _text(payload['error_message']) ?? _text(event['error_message']);
    final progress = _intValue(event['progress']);
    String title;
    String? detail;
    var failed = status == 'failed';

    if (type == 'legacy_agent.completed' ||
        type == 'task.completed' ||
        type == 'completed' ||
        status == 'success') {
      title = '生成完成';
      detail = _resultDetail(result);
    } else if (type == 'task.cancelled' || status == 'cancelled') {
      title = '任务已取消';
      detail = message;
    } else if (type == 'task.recovered') {
      title = '任务已恢复';
      detail = message;
    } else if (type == 'task.recovery_exhausted' ||
        type == 'task.failed' ||
        status == 'failed') {
      title = '任务失败';
      detail = error ?? message;
      failed = true;
    } else {
      title = message ?? _statusLabel(status);
      if (progress != null) detail = '进度 $progress%';
    }

    title = _oneLine(title);
    detail = detail == null ? null : _oneLine(detail);
    final uniqueKey = '${event['created_at']}|$title|$detail';
    if (!seen.add(uniqueKey)) continue;
    add(
      title: title,
      detail: detail,
      at: event['created_at'],
      failed: failed,
      key: _intValue(event['sequence']) ?? index,
    );
  }

  // The task row (which already merged the owning session's terminal state) is
  // the authority for the outcome shown on the card. Event rows can disagree
  // after a retry or a late session update, so drop contradicting terminal
  // rows instead of showing "生成完成" and "任务失败" together.
  if (const {'success', 'failed', 'cancelled'}.contains(taskStatus)) {
    entries.removeWhere((entry) {
      final kind = _timelineTerminalKind(entry.title);
      return kind != null && kind != taskStatus;
    });
  }

  final completedAt = _text(task['completed_at']);
  if (completedAt != null) {
    final hasTerminal = entries.any(
      (entry) => _timelineTerminalKind(entry.title) != null,
    );
    if (!hasTerminal) {
      // cancelled/failed 任务同样有 completed_at，不能因为该字段存在就补
      // 「生成完成」，否则取消任务的时间线会自相矛盾。
      if (taskStatus == 'cancelled') {
        add(
          title: '任务已取消',
          detail: _durationLabel(task['started_at'], completedAt),
          at: completedAt,
        );
      } else if (taskStatus == 'failed') {
        add(
          title: '任务失败',
          detail: _text(task['error_message']),
          at: completedAt,
          failed: true,
        );
      } else if (taskStatus == 'success') {
        add(
          title: '生成完成',
          detail: _durationLabel(task['started_at'], completedAt),
          at: completedAt,
        );
      }
    }
  }
  return entries;
}

String? _durationLabel(Object? startedAt, Object? completedAt) {
  final start = parseServerTime(startedAt);
  final end = parseServerTime(completedAt);
  if (start == null || end == null) return null;
  final seconds = end.difference(start).inSeconds;
  if (seconds < 0) return null;
  if (seconds < 60) return '耗时 $seconds 秒';
  final minutes = seconds ~/ 60;
  final rest = seconds % 60;
  return rest == 0 ? '耗时 $minutes 分钟' : '耗时 $minutes 分 $rest 秒';
}

String? _resultDetail(Map<String, dynamic> result) {
  final source = _text(result['source_file']);
  final filename = _text(result['filename']);
  final parts = [
    if (source != null) '来源：$source',
    if (filename != null) '产出：${_displayFilename(filename)}',
  ];
  return parts.isEmpty ? null : parts.join(' · ');
}

Map<String, dynamic> _asMap(Object? value) {
  if (value is Map) {
    return {for (final entry in value.entries) '${entry.key}': entry.value};
  }
  if (value is String && value.trim().isNotEmpty) {
    try {
      final decoded = jsonDecode(value);
      if (decoded is Map) {
        return {
          for (final entry in decoded.entries) '${entry.key}': entry.value,
        };
      }
    } on FormatException {
      return const {};
    }
  }
  return const {};
}

String? _text(Object? value) {
  if (value == null) return null;
  final text = value.toString().trim();
  return text.isEmpty ? null : text;
}

int? _intValue(Object? value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  return int.tryParse(value?.toString() ?? '');
}

String _oneLine(String text) {
  return text.replaceAll(RegExp(r'\s+'), ' ').trim();
}

String _shortId(String id) {
  final value = id.trim();
  if (value.isEmpty) return '未知';
  if (value.length <= 8) return value;
  return value.substring(value.length - 8);
}

String _formatDateTime(Object? raw) {
  final value = parseServerTime(raw);
  if (value == null) return '时间未知';
  return '${_two(value.month)}-${_two(value.day)} '
      '${_two(value.hour)}:${_two(value.minute)}';
}

String _formatClock(Object? raw) {
  final value = parseServerTime(raw);
  if (value == null) return '--:--';
  return '${_two(value.hour)}:${_two(value.minute)}';
}

String _two(int value) => value.toString().padLeft(2, '0');
