import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../domain/models/workflow_models.dart';
import '../infrastructure/errors/failure_text.dart';
import '../infrastructure/workflow/workflow_cache.dart';
import '../infrastructure/workflow/workflow_client.dart';
import 'auth_controller.dart';

class WorkflowState {
  const WorkflowState({
    this.snapshot = const WorkflowSnapshot(),
    this.active = false,
    this.refreshing = false,
    this.error,
    this.events = const [],
    this.restoredAt,
  });
  final WorkflowSnapshot snapshot;
  final bool active, refreshing;
  final String? error;
  final List<WorkflowEvent> events;

  /// When set, the run was restored from the local cache instead of a live
  /// subscription. The page shows a banner so the user knows the data is a
  /// snapshot, not a fresh connection.
  final DateTime? restoredAt;
}

class WorkflowController extends StateNotifier<WorkflowState> {
  WorkflowController(this.client, {this.cache, this.scope = 'default'})
    : super(const WorkflowState());
  final WorkflowClient client;
  final WorkflowCache? cache;
  final String scope;
  StreamSubscription<Map<String, dynamic>>? _subscription;
  Timer? _pollTimer;
  Timer? _persistTimer;
  String _lastInput = '';
  int _operation = 0;
  bool _current(int op) => mounted && op == _operation;

  /// 服务端在任务分解阶段也会保留一条记录，restored/polling 需要把它
  /// 当作仍在运行，否则断线后无法自动接上。
  static bool _isRunning(String status) =>
      status == 'running' ||
      status == 'queued' ||
      status == 'decomposing' ||
      status == 'connecting';

  /// Restore the last run from the local cache, then calibrate against the
  /// server: a run that is still executing switches to polling, a finished run
  /// keeps its cached terminal state.
  Future<void> restore() async {
    final store = cache;
    if (store == null || state.snapshot.id != null) return;
    final entry = await store.read(scope);
    if (!mounted || entry == null || entry.snapshot.id == null) return;
    _lastInput = entry.input;
    state = WorkflowState(
      snapshot: entry.snapshot,
      events: entry.events,
      restoredAt: entry.savedAt,
    );
    unawaited(_calibrate());
  }

  Future<void> _calibrate() async {
    final id = state.snapshot.id;
    if (id == null) return;
    try {
      final snapshot = await client.status(id);
      if (!mounted || state.snapshot.id != id) return;
      final running = _isRunning(snapshot.status);
      state = WorkflowState(
        snapshot: snapshot,
        events: state.events,
        active: running,
        restoredAt: state.restoredAt,
      );
      if (running) _startPolling();
    } catch (_) {
      // Keep the cached snapshot; the user can still query manually.
    }
  }

  void _startPolling() {
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(const Duration(seconds: 3), (_) async {
      final id = state.snapshot.id;
      if (!mounted || id == null || !state.active) {
        _stopPolling();
        return;
      }
      try {
        final snapshot = await client.status(id);
        if (!mounted || state.snapshot.id != id) return;
        state = WorkflowState(
          snapshot: snapshot,
          events: state.events,
          active: !snapshot.terminal,
          restoredAt: state.restoredAt,
        );
        if (snapshot.terminal) _stopPolling();
      } catch (_) {
        // Transient errors are expected while polling; keep the last snapshot.
      }
    });
  }

  void _stopPolling() {
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  void _schedulePersist() {
    final store = cache;
    if (store == null) return;
    _persistTimer?.cancel();
    _persistTimer = Timer(const Duration(milliseconds: 300), () {
      unawaited(
        store.write(
          scope,
          WorkflowCacheEntry(
            snapshot: state.snapshot,
            events: state.events,
            savedAt: DateTime.now(),
            input: _lastInput,
          ),
        ),
      );
    });
  }

  Future<void> execute(String input, {int timeout = 1800}) async {
    if (!mounted || state.active || state.refreshing) return;
    if (input.trim().isEmpty || timeout < 60 || timeout > 3600) {
      state = const WorkflowState(error: '请输入任务描述，超时范围为 60 至 3600 秒');
      return;
    }
    _lastInput = input;
    _stopPolling();
    final op = ++_operation;
    state = const WorkflowState(
      active: true,
      snapshot: WorkflowSnapshot(status: 'connecting'),
    );
    try {
      final stream = await client.execute(input, timeout);
      if (!_current(op)) {
        await stream.take(0).drain<void>();
        return;
      }
      _subscription = stream.listen(
        (event) {
          if (!_current(op) || !state.active) return;
          try {
            _ingest(event);
          } catch (_) {
            _failed(op, '工作流事件格式异常，执行结果未知');
          }
        },
        onError: (Object error) =>
            _failed(op, '${streamFailureText(error)}；执行结果未知，可查询状态'),
        onDone: () {
          if (_current(op) && state.active) _failed(op, '响应提前结束，执行结果未知，可查询状态');
        },
      );
    } catch (error) {
      // The open call fails on non-2xx, so keep the readable reason (for
      // example "接口不存在" or "磁盘空间不足") instead of a generic line.
      _failed(op, '${streamFailureText(error)}；执行结果未知，请核对任务状态');
    }
  }

  void _ingest(Map<String, dynamic> event) {
    final old = state.snapshot;
    final type = event['event'] as String;
    final id = event['workflow_id'];
    var nodes = old.nodes;
    var status = old.status;
    Object? summary = old.summary;
    String? error;
    var active = true;
    switch (type) {
      case 'heartbeat':
        // 任务分解最长可耗时一分钟以上。心跳本身不进入事件列表，但把阶段
        // 映射到状态，页面就能从「连接中」切到「正在拆解任务」，避免用户
        // 以为连接卡死。
        final stage = event['stage'];
        if (stage is String && stage.trim().isNotEmpty) {
          state = WorkflowState(
            active: state.active,
            snapshot: WorkflowSnapshot(
              id: old.id,
              status: stage.trim(),
              nodes: old.nodes,
              summary: old.summary,
            ),
            events: state.events,
            restoredAt: state.restoredAt,
          );
          _schedulePersist();
        }
        return;
      case 'workflow_started':
        // 服务端在任务分解前就分配 workflow_id 并标记 decomposing，
        // 沿用该阶段让页面从首帧起显示「正在拆解任务」。
        final stage = event['stage'];
        status = stage is String && stage.trim().isNotEmpty
            ? stage.trim()
            : 'running';
      case 'task_graph_generated':
        nodes = (event['nodes'] as List)
            .map(
              (n) => WorkflowNode.fromJson(Map<String, dynamic>.from(n as Map)),
            )
            .toList();
        status = 'running';
      case 'node_started':
      case 'node_completed':
      case 'node_failed':
        nodes = nodes
            .map((n) => n.id == event['node_id'] ? n.update(event) : n)
            .toList();
      case 'workflow_completed':
        status = event['status'] as String? ?? 'unknown';
        summary = event['summary'];
        active = false;
      case 'workflow_error':
        status = 'failed';
        // 失败工作流可能带 summary（含失败节点与完成率），优先采用，
        // 避免摘要区停留在上一帧或为空。
        summary = event['summary'] ?? summary;
        // The server names the failing stage (`decomposition_failed`, ...) and
        // pairs it with a readable message. Keeping that text makes the failure
        // diagnosable; a generic line hides which stage actually broke.
        final stage = event['error'];
        final message = event['message'];
        error = message is String && message.trim().isNotEmpty
            ? message.trim()
            : stage is String && stage.trim().isNotEmpty
            ? '工作流执行失败：${stage.trim()}'
            : '工作流执行失败，请检查输入或服务配置';
        active = false;
    }
    state = WorkflowState(
      active: active,
      error: error,
      snapshot: WorkflowSnapshot(
        id: id is String && id != 'pending' ? id : old.id,
        status: status,
        nodes: nodes,
        summary: summary,
      ),
      events: [
        ...state.events,
        WorkflowEvent.fromJson(event),
      ].reversed.take(100).toList().reversed.toList(),
    );
    _schedulePersist();
    if (!active) {
      unawaited(_cancelStream());
    }
  }

  void _failed(int op, String message) {
    if (!_current(op) || !state.active) return;
    final old = state.snapshot;
    state = WorkflowState(
      snapshot: WorkflowSnapshot(
        id: old.id,
        status: 'disconnected',
        nodes: old.nodes,
        summary: old.summary,
      ),
      events: state.events,
      error: message,
    );
    _schedulePersist();
    unawaited(_cancelStream());
  }

  Future<void> _cancelStream() async {
    final subscription = _subscription;
    _subscription = null;
    try {
      await subscription?.cancel();
    } catch (_) {
      // A broken stream can fail to cancel; there is nothing else to recover.
    }
  }

  Future<void> disconnect() async {
    if (!mounted) return;
    ++_operation;
    _stopPolling();
    final old = state.snapshot;
    // The local subscription is gone, so no node can advance anymore. Mark
    // every unfinished node cancelled instead of leaving a stale "running" or
    // "pending" card behind a graph that already reads 0/N finished.
    final nodes = old.nodes
        .map((n) => n.terminal ? n : n.copyWith(status: 'cancelled'))
        .toList();
    state = WorkflowState(
      snapshot: WorkflowSnapshot(
        id: old.id,
        status: old.terminal ? old.status : 'disconnected',
        nodes: nodes,
        summary: old.summary,
      ),
      events: state.events,
      error: old.id == null
          ? '本地连接已断开，服务端可能仍在运行；暂无工作流 ID，无法查询状态'
          : '本地连接已断开，服务端可能仍在运行；可查询状态',
    );
    _schedulePersist();
    await _cancelStream();
  }

  Future<void> refresh() async {
    if (!mounted ||
        state.active ||
        state.refreshing ||
        state.snapshot.id == null) {
      return;
    }
    final op = ++_operation;
    final previous = state;
    state = WorkflowState(
      snapshot: previous.snapshot,
      refreshing: true,
      events: previous.events,
    );
    try {
      final snapshot = await client.status(previous.snapshot.id!);
      if (_current(op)) {
        final running = _isRunning(snapshot.status);
        state = WorkflowState(
          snapshot: snapshot,
          events: previous.events,
          active: running,
          restoredAt: previous.restoredAt,
        );
        _schedulePersist();
        if (running) _startPolling();
      }
    } catch (error) {
      if (_current(op)) {
        state = WorkflowState(
          snapshot: previous.snapshot,
          events: previous.events,
          error: '状态查询失败：${streamFailureText(error)}',
          restoredAt: previous.restoredAt,
        );
      }
    }
  }

  /// Re-attach to a run whose local subscription dropped. The server is the
  /// source of truth: a still-running graph switches to polling, a finished
  /// graph keeps its terminal state so the user can read the result.
  Future<void> recover() async {
    if (!mounted || state.snapshot.id == null) return;
    if (state.active || state.refreshing) return;
    await refresh();
  }

  /// The input that produced the current run, used by the retry entry.
  String get lastInput => _lastInput;

  @override
  void dispose() {
    ++_operation;
    _stopPolling();
    _persistTimer?.cancel();
    unawaited(_cancelStream());
    super.dispose();
  }
}

final workflowControllerProvider =
    StateNotifierProvider.autoDispose<WorkflowController, WorkflowState>((ref) {
      final scope =
          ref.watch(
            authControllerProvider.select((s) => s.session?.accessTokenRef),
          ) ??
          'anonymous';
      ref.watch(apiBaseUrlProvider);
      return WorkflowController(
        WorkflowClient(ref.watch(authenticatedClientProvider)),
        cache: ref.watch(workflowCacheProvider),
        scope: scope,
      );
    });
