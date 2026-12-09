// ignore_for_file: curly_braces_in_flow_control_structures
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../application/agent_session_providers.dart';
import '../application/auth_controller.dart';
import '../application/workbench_controller.dart';
import '../infrastructure/agent/agent_session_client.dart';
import '../infrastructure/auth/cloud_auth_client.dart';
import '../utils/server_time.dart';
import 'account_overlays.dart';
import 'agent_stats_dialog.dart';
import 'dialog_controllers.dart';
import 'project_files_page.dart';
import 'snapshot_files_page.dart';
import 'snapshot_tag.dart';
import 'shell_scaffold.dart';
import 'validated_field.dart';

String _formatSessionTime(Object? value) {
  final time = parseServerTime(value);
  if (time == null) return '更新时间未知';
  String two(int part) => part.toString().padLeft(2, '0');
  return '更新于 ${time.year}-${two(time.month)}-${two(time.day)} '
      '${two(time.hour)}:${two(time.minute)}';
}

String _sessionStatusLabel(String status) {
  return switch (status.trim().toLowerCase()) {
    'running' => '运行中',
    'completed' || 'success' => '已完成',
    'failed' || 'error' => '失败',
    'cancelled' || 'canceled' => '已取消',
    'pending' || 'queued' => '等待中',
    'paused' => '已暂停',
    _ => '状态未知',
  };
}

String _sessionFilesLabel(int generated, int total) {
  if (total <= 0) {
    return generated > 0 ? '已生成 $generated 个文件' : '暂无文件产出';
  }
  if (generated <= 0) return '待生成 $total 个文件';
  return '已生成 $generated/$total 个文件';
}

bool _looksLikeGeneratedSessionId(String value) {
  final text = value.trim().toLowerCase();
  if (text.startsWith('desktop-probe-')) return true;
  return RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
  ).hasMatch(text);
}

String _shortSessionId(String id) {
  final parts = id
      .split(RegExp(r'[-_]'))
      .where((part) => part.trim().isNotEmpty)
      .toList();
  final tail = parts.isEmpty ? id.trim() : parts.last;
  if (tail.isEmpty) return '未知';
  return tail.length <= 12 ? tail : tail.substring(tail.length - 8);
}

String _sessionTitle(AgentSession session) {
  final requirement = session.requirement.trim();
  if (requirement.isNotEmpty &&
      requirement != session.id &&
      !_looksLikeGeneratedSessionId(requirement)) {
    return requirement;
  }
  return '会话 ${_shortSessionId(session.id)}';
}

String _progressHint(AgentSession session) {
  if (session.reconnectable) return '任务仍在运行，可恢复实时进度。';
  return switch (session.status.trim().toLowerCase()) {
    'running' => '该会话正在其他设备或服务进程中运行，本机只能查看历史，无法恢复实时进度。',
    'completed' => '会话已完成，实时进度已结束，可查看项目文件。',
    'failed' => '会话执行失败，实时进度已结束。',
    'cancelled' || 'canceled' => '会话已取消，实时进度已结束。',
    _ => '该会话已结束，无法恢复实时进度。',
  };
}

String _snapshotFailure(Object error) {
  if (error is CloudAuthException && error.statusCode == 404) {
    return '快照不可用：该会话的项目文件已被清理或无法访问。'
        '请返回工作台重新运行任务，或改用桌面端查看。';
  }
  return '快照读取失败：$error';
}

class AgentHistoryPage extends ConsumerStatefulWidget {
  const AgentHistoryPage({super.key});
  @override
  ConsumerState<AgentHistoryPage> createState() => _AgentHistoryPageState();
}

class _AgentHistoryPageState extends ConsumerState<AgentHistoryPage> {
  bool busy = false;
  // Bumped on account change so a late stats/mutation result cannot open a
  // dialog or message belonging to the previous account.
  int _epoch = 0;

  void _resetAccount() {
    _epoch++;
    closeAccountOverlays(context);
    setState(() => busy = false);
  }

  Future<void> run(String failure, Future<void> Function() action) async {
    if (busy || !mounted) return;
    final epoch = _epoch;
    setState(() => busy = true);
    try {
      await action();
    } catch (e) {
      if (mounted && epoch == _epoch)
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('$failure：$e')));
    } finally {
      if (mounted && epoch == _epoch) setState(() => busy = false);
    }
  }

  Future<void> showStats() {
    final epoch = _epoch;
    return run('统计读取失败', () async {
      final api = ref.read(authenticatedClientProvider);
      final results = await Future.wait([
        api.requestJson('/api/v1/agent/token-usage'),
        api.requestJson('/api/v1/agent/cache/stats'),
        api.requestJson('/api/v1/agent/learning/stats'),
        api.requestJson('/api/v1/agent/concurrent-limits/recommended'),
      ]);
      if (!mounted || epoch != _epoch) return;
      showDialog<void>(
        context: context,
        builder: (_) => AgentStatsDialog(
          usage: results[0],
          cache: results[1],
          learning: results[2],
          limits: results[3],
        ),
      );
    });
  }

  Future<void> clearCache() => run('缓存清理失败', () async {
    final epoch = _epoch;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('清理 Agent 缓存'),
        content: const Text('确认清理当前 Agent 缓存吗？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('清理'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await ref
        .read(authenticatedClientProvider)
        .requestJson('/api/v1/agent/cache/clear', method: 'POST');
    if (mounted && epoch == _epoch)
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('缓存清理请求已提交')));
  });

  Future<void> updateLimit() => run('更新失败', () async {
    final epoch = _epoch;
    final api = ref.read(authenticatedClientProvider);
    final updated = await showDialog<bool>(
      context: context,
      builder: (_) => _ConcurrentLimitDialog(
        onSave: (role, limit) => api.requestJson(
          '/api/v1/agent/concurrent-limits'
          '?role=${Uri.encodeQueryComponent(role)}&new_limit=$limit',
          method: 'PUT',
        ),
      ),
    );
    if (updated != true || !mounted || epoch != _epoch) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('并发限制已更新')));
  });

  @override
  Widget build(BuildContext context) {
    ref.listen(
      authControllerProvider.select((s) => s.session?.accessTokenRef),
      (_, __) => _resetAccount(),
    );
    ref.listen(apiBaseUrlProvider, (_, __) => _resetAccount());
    // 与自定义 Provider 页保持一致：明确 normal 账号前置禁用管理员操作，
    // 避免用户填完弹窗点保存才收到 403；权限未知时放行交后端鉴权。
    final permissionLevel = ref.watch(
      authControllerProvider.select((s) => s.session?.permissionLevel),
    );
    final canManage = switch (permissionLevel) {
      'normal' => false,
      _ => true,
    };
    return ShellScaffold(
      title: 'Agent 会话',
      actions: [
        IconButton(
          tooltip: 'Agent 统计',
          icon: const Icon(Icons.analytics_outlined),
          onPressed: busy ? null : showStats,
        ),
        IconButton(
          tooltip: '清理缓存',
          icon: const Icon(Icons.cleaning_services_outlined),
          onPressed: busy ? null : clearCache,
        ),
        IconButton(
          tooltip: canManage ? '并发限制' : '并发限制（需管理员权限）',
          icon: const Icon(Icons.tune),
          onPressed: busy
              ? null
              : canManage
              ? updateLimit
              : () => ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                    content: Text('当前账号无管理员权限，无法调整并发限制；如需调整请联系管理员'),
                  ),
                ),
        ),
        IconButton(
          tooltip: '刷新',
          icon: const Icon(Icons.refresh),
          onPressed: busy ? null : () => ref.invalidate(agentSessionsProvider),
        ),
      ],
      body: ref
          .watch(agentSessionsProvider)
          .when(
            loading: () => const Center(child: CircularProgressIndicator()),
            error: (_, _) => Center(
              child: TextButton(
                onPressed: () => ref.invalidate(agentSessionsProvider),
                child: const Text('加载失败，点击重试'),
              ),
            ),
            data: (sessions) => sessions.isEmpty
                ? const Center(
                    child: Text(
                      '暂无 Agent 会话\n日常聊天记录请到「聊天」查看',
                      textAlign: TextAlign.center,
                    ),
                  )
                : ListView.builder(
                    padding: EdgeInsets.only(
                      bottom: 24 + MediaQuery.paddingOf(context).bottom,
                    ),
                    // One extra row for the end-of-list hint so users know the
                    // list is complete instead of assuming more items failed
                    // to load.
                    itemCount: sessions.length + 1,
                    itemBuilder: (context, index) {
                      if (index == sessions.length) {
                        return const Padding(
                          key: Key('agentSessionsEnd'),
                          padding: EdgeInsets.symmetric(vertical: 16),
                          child: Center(
                            child: Text(
                              '已全部加载',
                              style: TextStyle(fontSize: 12),
                            ),
                          ),
                        );
                      }
                      final session = sessions[index];
                      return _SessionCard(
                        session: session,
                        onTap: () => Navigator.of(context).push(
                          MaterialPageRoute(
                            builder: (_) =>
                                AgentSessionDetailPage(id: session.id),
                          ),
                        ),
                      );
                    },
                  ),
          ),
    );
  }
}

/// A history row that grows with its failure text.
///
/// [ListTile] clamps a multi-line subtitle to a fixed height, which clipped the
/// last row's failure reason so it could never be read even at the bottom of the
/// list. A plain column lets the row take the space it needs and the list
/// scroll past it.
class _SessionCard extends StatelessWidget {
  const _SessionCard({required this.session, required this.onTap});

  final AgentSession session;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final failure = session.error?.trim();
    final hasFailure = failure != null && failure.isNotEmpty;
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              _sessionTitle(session),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodyLarge,
            ),
            const SizedBox(height: 4),
            Text(
              '${_sessionStatusLabel(session.status)} · '
              '${_sessionFilesLabel(session.generated, session.total)}',
              style: theme.textTheme.bodySmall,
            ),
            const SizedBox(height: 2),
            Text(
              _formatSessionTime(session.updatedAt),
              style: theme.textTheme.bodySmall,
            ),
            if (hasFailure) ...[
              const SizedBox(height: 4),
              Text(
                '失败原因：$failure',
                key: const Key('agentSessionFailure'),
                // Keep long server errors to two lines in the list so they do
                // not push rows apart; the full text is available on the
                // session detail page.
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class AgentSessionDetailPage extends ConsumerStatefulWidget {
  const AgentSessionDetailPage({super.key, required this.id});
  final String id;
  @override
  ConsumerState<AgentSessionDetailPage> createState() => _DetailState();
}

class _DetailState extends ConsumerState<AgentSessionDetailPage> {
  bool busy = false;
  bool snapshotsBusy = false;
  String? error;
  Timer? _pollTimer;
  // Bumped on account change so an in-flight snapshot/diff/rollback result
  // cannot open an overlay or write state for the previous account.
  int _epoch = 0;

  // 运行中的会话不会主动推送状态，靠轮询让「状态/文件数」在任务结束前后都能收敛。
  void _ensurePolling(String status) {
    final normalized = status.trim().toLowerCase();
    final terminal =
        normalized == 'completed' ||
        normalized == 'failed' ||
        normalized == 'cancelled' ||
        normalized == 'revoked';
    if (terminal) {
      _pollTimer?.cancel();
      _pollTimer = null;
      return;
    }
    _pollTimer ??= Timer.periodic(const Duration(seconds: 3), (_) {
      if (!mounted) return;
      ref.invalidate(agentSessionDetailProvider(widget.id));
    });
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    super.dispose();
  }

  void _resetAccount() {
    _epoch++;
    closeAccountOverlays(context);
    setState(() {
      busy = false;
      snapshotsBusy = false;
    });
  }

  Future<void> showSnapshots(String id) async {
    if (snapshotsBusy || !mounted) return;
    final epoch = _epoch;
    setState(() {
      snapshotsBusy = true;
      error = null;
    });
    try {
      final items = await ref.read(agentSessionClientProvider).snapshots(id);
      if (!mounted || epoch != _epoch) return;
      showModalBottomSheet<void>(
        context: context,
        builder: (sheetContext) => ListView(
          children: [
            if (items.isEmpty) const ListTile(dense: true, title: Text('暂无快照')),
            for (final item in items)
              ListTile(
                title: Tooltip(
                  message: '${item['tag'] ?? item['id'] ?? '快照'}',
                  child: Text(
                    shortSnapshotTag('${item['tag'] ?? item['id'] ?? '快照'}'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                subtitle: Text(
                  '${item['message'] ?? item['created_at'] ?? ''}',
                ),
                onTap: () async {
                  final openEpoch = _epoch;
                  final tag = '${item['tag'] ?? item['id'] ?? ''}';
                  if (tag.isEmpty) return;
                  Navigator.pop(sheetContext);
                  final restored = await Navigator.of(context).push<String>(
                    MaterialPageRoute(
                      builder: (_) => SnapshotFilesPage(
                        sessionId: id,
                        tag: tag,
                        message: '${item['message'] ?? ''}',
                      ),
                    ),
                  );
                  if (restored == null || !mounted || openEpoch != _epoch) {
                    return;
                  }
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(restored),
                      behavior: SnackBarBehavior.floating,
                    ),
                  );
                },
                trailing: IconButton(
                  tooltip: '回滚',
                  icon: const Icon(Icons.restore),
                  onPressed: () async {
                    final rollbackEpoch = _epoch;
                    final tag = '${item['tag'] ?? item['id'] ?? ''}';
                    if (tag.isEmpty) return;
                    Navigator.pop(sheetContext);
                    final confirmed = await showDialog<bool>(
                      context: context,
                      builder: (dialogContext) => AlertDialog(
                        title: const Text('确认回滚'),
                        content: Text('将回滚到快照 $tag，当前未提交修改可能丢失。'),
                        actions: [
                          TextButton(
                            onPressed: () =>
                                Navigator.pop(dialogContext, false),
                            child: const Text('取消'),
                          ),
                          FilledButton(
                            onPressed: () => Navigator.pop(dialogContext, true),
                            child: const Text('确认'),
                          ),
                        ],
                      ),
                    );
                    if (confirmed == true) {
                      if (mounted && rollbackEpoch == _epoch)
                        setState(() => error = null);
                      try {
                        await ref
                            .read(agentSessionClientProvider)
                            .rollback(id, tag);
                        if (mounted && rollbackEpoch == _epoch)
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text('已回滚到快照 $tag'),
                              behavior: SnackBarBehavior.floating,
                            ),
                          );
                      } catch (e) {
                        if (mounted && rollbackEpoch == _epoch)
                          setState(() => error = '回滚失败：$e');
                      }
                    }
                  },
                ),
              ),
            if (items.length >= 2)
              ListTile(
                leading: const Icon(Icons.compare_arrows),
                title: const Text('比较最新两个快照'),
                onTap: () async {
                  final diffEpoch = _epoch;
                  final from =
                      '${items[items.length - 2]['tag'] ?? items[items.length - 2]['id'] ?? ''}';
                  final to = '${items.last['tag'] ?? items.last['id'] ?? ''}';
                  Navigator.pop(sheetContext);
                  if (mounted && diffEpoch == _epoch)
                    setState(() => error = null);
                  try {
                    final diff = await ref
                        .read(agentSessionClientProvider)
                        .diff(id, from, to);
                    if (!mounted || diffEpoch != _epoch) return;
                    showDialog<void>(
                      context: context,
                      builder: (dialogContext) => AlertDialog(
                        title: const Text('快照差异'),
                        content: SizedBox(
                          width: double.maxFinite,
                          child: SingleChildScrollView(
                            child: SelectableText(diff.isEmpty ? '没有差异' : diff),
                          ),
                        ),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(dialogContext),
                            child: const Text('关闭'),
                          ),
                        ],
                      ),
                    );
                  } catch (e) {
                    if (mounted && diffEpoch == _epoch)
                      setState(() => error = '差异读取失败：$e');
                  }
                },
              ),
          ],
        ),
      );
    } catch (e) {
      if (mounted && epoch == _epoch)
        setState(() => error = _snapshotFailure(e));
    } finally {
      if (mounted && epoch == _epoch) setState(() => snapshotsBusy = false);
    }
  }

  Future<void> reconnect(AgentSession session) async {
    final account = ref.read(authControllerProvider).session?.accessTokenRef;
    if (account == null || busy) return;
    final controller = ref.read(workbenchControllerProvider.notifier);
    setState(() {
      busy = true;
      error = null;
    });
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('恢复实时进度？'),
        content: const Text('将断开工作台当前的本地订阅，服务端任务会继续运行。恢复后只接收后续进度，历史步骤不会重放。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('断开并重连'),
          ),
        ],
      ),
    );
    try {
      if (!mounted ||
          confirmed != true ||
          ref.read(authControllerProvider).session?.accessTokenRef != account) {
        return;
      }
      final latest = await ref
          .read(agentSessionClientProvider)
          .detail(session.id);
      if (!mounted ||
          ref.read(authControllerProvider).session?.accessTokenRef != account) {
        return;
      }
      if (!latest.reconnectable) throw StateError('任务已结束或当前进程无可重连任务，请刷新详情');
      await controller.startGeneration(
        accessTokenRef: account,
        requirement: latest.requirement.isEmpty ? '恢复事件连接' : latest.requirement,
        resumeSessionId: latest.id,
      );
      if (mounted) Navigator.of(context).popUntil((route) => route.isFirst);
    } catch (_) {
      if (mounted) setState(() => error = '恢复未成功，请刷新详情后重试');
    } finally {
      if (mounted) setState(() => busy = false);
    }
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
        title: const Text('会话详情'),
        actions: [
          IconButton(
            tooltip: '刷新状态',
            icon: const Icon(Icons.refresh),
            onPressed: () =>
                ref.invalidate(agentSessionDetailProvider(widget.id)),
          ),
        ],
      ),
      body: ref
          .watch(agentSessionDetailProvider(widget.id))
          .when(
            loading: () => const Center(child: CircularProgressIndicator()),
            error: (error, _) {
              // 会话在页面停留期间过期时，接口返回 401。此时继续显示「状态查询
              // 失败，点击重试」会把凭据失效误报成服务端故障，用户会反复点重试。
              // 直接给出登录过期提示（认证客户端已清会话，根路由会切到登录页）。
              final expired =
                  error is CloudAuthException && error.statusCode == 401;
              if (expired) {
                return Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text('登录已过期，请重新登录', textAlign: TextAlign.center),
                  ),
                );
              }
              return Center(
                child: TextButton(
                  onPressed: () =>
                      ref.invalidate(agentSessionDetailProvider(widget.id)),
                  child: const Text('状态查询失败，点击重试'),
                ),
              );
            },
            data: (session) {
              _ensurePolling(session.status);
              return ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  SelectableText(_sessionTitle(session)),
                  const SizedBox(height: 16),
                  Text(
                    '状态：${_sessionStatusLabel(session.status)}\n'
                    '文件：${_sessionFilesLabel(session.generated, session.total)}',
                  ),
                  const SizedBox(height: 8),
                  Text(_progressHint(session)),
                  if (session.error?.trim().isNotEmpty == true)
                    Text('失败原因：${session.error!.trim()}'),
                  if (error != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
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
                          if (!snapshotsBusy &&
                              !busy &&
                              error!.startsWith('快照读取失败'))
                            TextButton(
                              key: const Key('snapshotRetryButton'),
                              onPressed: () => showSnapshots(session.id),
                              child: const Text('重试'),
                            ),
                        ],
                      ),
                    ),
                  if (session.projectPath?.isNotEmpty == true &&
                      session.status != 'cancelled')
                    OutlinedButton(
                      onPressed: () => Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) => ProjectFilesPage(
                            project: session.projectPath!,
                            title: _sessionTitle(session),
                          ),
                        ),
                      ),
                      child: const Text('查看项目文件'),
                    ),
                  OutlinedButton(
                    key: const Key('snapshotButton'),
                    onPressed: snapshotsBusy
                        ? null
                        : () => showSnapshots(session.id),
                    child: snapshotsBusy
                        ? const Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(strokeWidth: 2),
                              ),
                              SizedBox(width: 8),
                              Text('正在读取快照…'),
                            ],
                          )
                        : const Text('查看快照'),
                  ),
                  FilledButton(
                    onPressed: session.reconnectable && !busy
                        ? () => reconnect(session)
                        : null,
                    child: Text(busy ? '正在确认' : '恢复实时进度'),
                  ),
                ],
              );
            },
          ),
    );
  }
}

/// 并发限制弹窗：本地校验正整数，失败时保留弹窗和输入。
class _ConcurrentLimitDialog extends StatefulWidget {
  const _ConcurrentLimitDialog({required this.onSave});

  final Future<Object?> Function(String role, int limit) onSave;

  @override
  State<_ConcurrentLimitDialog> createState() => _ConcurrentLimitDialogState();
}

class _ConcurrentLimitDialogState extends State<_ConcurrentLimitDialog> {
  final role = TextEditingController(text: 'default');
  final limit = TextEditingController(text: '1');
  String? roleError;
  String? limitError;
  String? error;
  String? hint;
  bool busy = false;

  @override
  void dispose() {
    role.dispose();
    limit.dispose();
    super.dispose();
  }

  Future<void> save() async {
    if (busy) return;
    final roleValue = role.text.trim();
    final limitValue = int.tryParse(limit.text.trim());
    setState(() {
      roleError = roleValue.isEmpty ? '请输入角色' : null;
      limitError = limitValue == null || limitValue < 1 ? '限制值必须为正整数' : null;
      error = null;
      hint = null;
    });
    if (roleError != null || limitError != null) return;

    setState(() => busy = true);
    try {
      await widget.onSave(roleValue, limitValue!);
      if (mounted) Navigator.pop(context, true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        busy = false;
        error = '更新失败';
        hint = '$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    // N2：弹窗走默认根 Navigator，Dialog 构建在 Overlay 上（不在会移除
    // viewInsets 的 Scaffold body 下），因此 Dialog 内建把 MediaQuery.viewInsets
    // 加到 AnimatedPadding 的避让是有效的。旧实现崩溃点是「字段区 Flexible +
    // 固定底部按钮栏」：键盘压缩可用高度后 Flexible 滚动区被压塌，字段被固定
    // 按钮盖住。这里去掉固定底栏，把整块内容（含取消/保存）放进单一
    // SingleChildScrollView，由 Dialog 给出的可用高度约束它，超出即自动可滚。
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 40, vertical: 24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: SingleChildScrollView(
          key: const Key('concurrentLimitScroll'),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(24, 20, 24, 12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text('调整并发限制', style: Theme.of(context).textTheme.titleLarge),
                const SizedBox(height: 16),
                ValidatedTextField(
                  key: const Key('concurrentLimitRoleField'),
                  controller: role,
                  enabled: !busy,
                  labelText: '角色',
                  errorText: roleError,
                  onClearError: () => setState(() => roleError = null),
                ),
                const SizedBox(height: 12),
                ValidatedTextField(
                  key: const Key('concurrentLimitValueField'),
                  controller: limit,
                  enabled: !busy,
                  keyboardType: TextInputType.number,
                  labelText: '限制值',
                  errorText: limitError,
                  onClearError: () => setState(() => limitError = null),
                ),
                if (error != null)
                  DialogErrorNotice(message: error!, detail: hint),
                if (busy)
                  const Padding(
                    padding: EdgeInsets.only(top: 12),
                    child: LinearProgressIndicator(),
                  ),
                const SizedBox(height: 8),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TextButton(
                      onPressed: busy ? null : () => Navigator.pop(context),
                      child: const Text('取消'),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      key: const Key('concurrentLimitSaveButton'),
                      onPressed: busy ? null : save,
                      child: Text(busy ? '保存中…' : '保存'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
