import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'auth_controller.dart';
import '../infrastructure/agent/agent_stream_client.dart';
import '../domain/models/unified_models.dart';
import '../infrastructure/sse/sse_parser.dart';
import '../domain/models/provider_key.dart';
import '../domain/models/agent_decision.dart';
import '../domain/models/generation_flags.dart';
import '../infrastructure/agent/agent_project_client.dart';

class WorkbenchState {
  const WorkbenchState({
    this.agent,
    this.session,
    this.task,
    this.modelContext,
    this.events = const <SseEvent>[],
    this.decisions = const [],
    this.decisionBusy = false,
    this.actionError,
    this.startRejected = false,
  });

  final Agent? agent;
  final Session? session;
  final Task? task;
  final ModelContext? modelContext;
  final List<SseEvent> events;
  final List<AgentDecision> decisions;
  final bool decisionBusy;
  final String? actionError;
  // True when `client.open` rejected the request before a server session was
  // confirmed. The UI uses this to offer "重新提交" instead of a reconnect that
  // can never succeed.
  final bool startRejected;
  bool get active => const {
    'running',
    'awaitingDecision',
    'stopping',
    'disconnected',
  }.contains(task?.status);
  String? get projectPath => task?.resultJson['project_path'] as String?;

  WorkbenchState copyWith({
    Agent? agent,
    Session? session,
    Task? task,
    ModelContext? modelContext,
    List<SseEvent>? events,
    List<AgentDecision>? decisions,
    bool? decisionBusy,
    String? actionError,
    bool clearActionError = false,
    bool? startRejected,
  }) {
    return WorkbenchState(
      agent: agent ?? this.agent,
      session: session ?? this.session,
      task: task ?? this.task,
      modelContext: modelContext ?? this.modelContext,
      events: events ?? this.events,
      decisions: decisions ?? this.decisions,
      decisionBusy: decisionBusy ?? this.decisionBusy,
      actionError: clearActionError ? null : actionError ?? this.actionError,
      startRejected: startRejected ?? this.startRejected,
    );
  }
}

class WorkbenchController extends StateNotifier<WorkbenchState> {
  WorkbenchController({
    SseParser? parser,
    AgentStreamClient? streamClient,
    AgentProjectClient? projectClient,
    this.reconcileInterval = const Duration(seconds: 6),
  }) : _parser = parser ?? SseParser(),
       _streamClient = streamClient,
       _projectClient = projectClient,
       super(
         WorkbenchState(
           agent: const Agent(
             id: 'desktop-agent',
             name: 'CodingMatrix Agent',
             status: 'idle',
           ),
         ),
       );

  final SseParser _parser;
  final AgentStreamClient? _streamClient;
  final AgentProjectClient? _projectClient;
  final Duration reconcileInterval;
  // A long generation emits thousands of frames; the UI only needs the tail,
  // and keeping every raw frame would grow the event log without bound.
  static const maxEvents = 100;

  // The orchestrate stream wraps ProgressMixin._report_progress payloads as
  // {"type":"progress","data":{step,phase,current,total,percentage,...}}.
  // Read those canonical names, keeping the legacy stage/progress aliases so
  // older frames keep working.
  static String? _stageOf(Map<String, dynamic>? data) {
    final stage = data?['step'] ?? data?['phase'] ?? data?['stage'];
    return stage is String ? stage : null;
  }

  static int? _percentOf(Map<String, dynamic>? data) {
    final value = data?['percentage'] ?? data?['progress'];
    return value is num ? value.toInt() : null;
  }

  // The engine reports per-file progress: every file restarts its own
  // current/total counter, so the raw percentage can jump backwards (33% after
  // the specs, then 12% when the first file starts). Rank the stages and keep
  // both the chip and the percentage moving forward only.
  static const _stageRanks = <String, int>{
    'connecting': 0,
    'initializing': 2,
    'mcp_tools_loaded': 3,
    'context_initialized': 4,
    'analyzing': 10,
    'running': 10,
    'analyzing_complexity': 11,
    'requirement_analysis': 12,
    'detecting_domain': 13,
    'designing_analysis': 14,
    'deep_evaluation': 15,
    'searching_history': 16,
    'deep_association': 17,
    'requirement_association': 18,
    'devil_review': 19,
    'building_result': 20,
    'evaluation': 21,
    'cache_hit': 21,
    'cache_loaded': 21,
    'architect_cache_hit': 21,
    'dynamic_topology_start': 22,
    'architecture_design': 23,
    'dynamic_topology_complete': 24,
    'dependency_graph': 25,
    'dependency_graph_built': 26,
    'incremental_analysis': 27,
    'incremental_plan': 28,
    'incremental_loaded': 29,
    'specs_completed': 30,
    'specs_failed': 30,
    'cost_estimation': 31,
    'pause_for_approval': 32,
    'pause_for_cost_approval': 32,
    'awaiting_user_decision': 32,
    'user_decision_timeout': 32,
    'refactor_start': 34,
    'generating_layer': 35,
    'starting_layer': 35,
    'config_generated': 36,
    'config_skipped': 36,
    'types_generated': 37,
    'openapi_generated': 38,
    'openapi_skipped': 38,
    'db_schema_generated': 39,
    'db_schema_skipped': 39,
    'start': 40,
    'generating_file': 40,
    'coding': 40,
    'file_generated': 41,
    'skipping_existing_file': 41,
    'file_rejected': 41,
    'react_tool_call': 42,
    'react_tool_result': 43,
    'react_generating': 44,
    'react_fallback': 44,
    'files_generated': 45,
    'applying_patch': 46,
    'patch_applied': 47,
    'refactor_file_generated': 47,
    'refactor_complete': 48,
    'cross_validation': 50,
    'cross_validation_skipped': 50,
    'validating_file': 51,
    'reviewing_file': 51,
    'api_contract_check': 52,
    'api_consistency_issue': 52,
    'test_execution': 53,
    'testing': 53,
    'test_passed': 54,
    'test_failed': 54,
    'tests_passed': 54,
    'tests_failed_recovering': 54,
    'auto_repair': 55,
    'repair_completed': 56,
    'recovery_success': 56,
    'recovery_failed': 56,
    'integrity_validated': 57,
    'validation_cache_hit': 57,
    'final_validation': 58,
    'layer_completed': 58,
    'saving_memory': 59,
    'generation_complete': 60,
    'complete': 100,
    'failed': 100,
    'cancelled': 100,
    'stopping': 100,
    'disconnected': 100,
  };

  static const _ephemeralEventTypes = <String>{
    'progress',
    'thinking',
    'file',
    'file_diff',
    'log',
    'message',
    'step_detail',
    'cost_update',
    'react_tool_call',
    'react_tool_result',
    'react_generating',
    'heartbeat',
  };

  static bool _isEphemeral(SseEvent event) =>
      _ephemeralEventTypes.contains(event.type);

  static bool _isDuplicateProgress(SseEvent previous, SseEvent next) {
    if (previous.type != 'progress' || next.type != 'progress') return false;
    return _stageOf(previous.data) == _stageOf(next.data) &&
        _percentOf(previous.data) == _percentOf(next.data) &&
        previous.data?['file_path'] == next.data?['file_path'];
  }

  // 引擎会在不同阶段之间重发更早的进度帧（例如「完整性校验通过 85」
  // 与「文件已生成 85」交替出现），只比较相邻帧会漏掉重复。这里回看
  // 最近若干帧，命中相同阶段+百分比+文件即视为重复。
  static const _progressDedupWindow = 6;

  static bool _hasRecentProgressDuplicate(
    List<SseEvent> events,
    SseEvent next,
  ) {
    if (next.type != 'progress') return false;
    final start = events.length - _progressDedupWindow;
    for (var i = events.length - 1; i >= (start < 0 ? 0 : start); i--) {
      if (_isDuplicateProgress(events[i], next)) return true;
    }
    return false;
  }

  // Token-level thinking frames arrive one fragment at a time. Buffer them and
  // commit only whole sentences so an interleaved progress frame cannot split a
  // sentence into a stray fragment row. Once a paragraph grows past this size,
  // start a new entry so `_eventLabel` never truncates the middle of the
  // reasoning away.
  // A period only ends a sentence when followed by whitespace or the end of
  // the buffer, so `src/main.py` stays in one piece.
  static final _sentenceBoundary = RegExp(r'[。！？!?；;\n]|\.(?=\s|$)');
  static const _maxThinkingParagraph = 1600;

  final StringBuffer _thinkingBuffer = StringBuffer();
  String? _thinkingAgent;

  int _generation = 0;
  int _decisionVersion = 0;
  StreamSubscription<String>? _streamSubscription;
  String? _activeAccessTokenRef;
  String? _lastRequirement;
  Timer? _reconcileTimer;
  bool _reconciling = false;

  bool _appendThinking(List<SseEvent> events, SseEvent event) {
    final agent = event.data?['agent'] as String?;
    var committed = false;
    if (_thinkingAgent != null && agent != _thinkingAgent) {
      committed = _flushThinking(events, all: true);
    }
    _thinkingAgent = agent;
    final message = event.data?['message'];
    if (message is String) {
      _thinkingBuffer.write(message);
    }
    return _flushThinking(events) || committed;
  }

  bool _flushThinking(List<SseEvent> events, {bool all = false}) {
    final buffer = _thinkingBuffer.toString();
    if (buffer.isEmpty) return false;
    var end = buffer.length;
    if (!all) {
      final matches = _sentenceBoundary.allMatches(buffer);
      if (matches.isEmpty) return false;
      end = matches.last.end;
    }
    final committed = buffer.substring(0, end).trim();
    final rest = buffer.substring(end);
    _thinkingBuffer.clear();
    if (rest.isNotEmpty) _thinkingBuffer.write(rest);
    if (committed.isEmpty) return false;
    // Merge into the last thinking row for this agent so a progress frame
    // between fragments does not open a second row for the same paragraph.
    for (var index = events.length - 1; index >= 0; index--) {
      final previous = events[index];
      if (previous.type != 'thinking') continue;
      if (previous.data?['agent'] != _thinkingAgent) break;
      final lastMessage = previous.data?['message'];
      if (lastMessage is String && lastMessage.length >= _maxThinkingParagraph) {
        break;
      }
      final merged = <String, dynamic>{...?previous.data};
      merged['message'] =
          '${lastMessage is String ? lastMessage : ''}$committed';
      events[index] = SseEvent(type: 'thinking', raw: previous.raw, data: merged);
      return true;
    }
    events.add(
      SseEvent(
        type: 'thinking',
        raw: '',
        data: {'agent': _thinkingAgent, 'message': committed},
      ),
    );
    return true;
  }

  List<SseEvent> ingestSseChunk(String chunk) {
    if (!mounted) return [];
    final parsed = _parser.push(chunk);
    if (parsed.isEmpty) {
      return parsed;
    }

    var task = state.task;
    var decisions = state.decisions;
    for (final event in parsed) {
      if (const {'success', 'failed', 'cancelled'}.contains(task?.status)) {
        continue;
      }
      if (event.type == 'critical_decisions') {
        final questions = event.data?['decisions'];
        if (questions is List) {
          decisions = questions
              .map(
                (value) => AgentDecision.fromJson(
                  Map<String, dynamic>.from(value as Map),
                ),
              )
              .toList();
          _decisionVersion++;
        }
      } else if (const {'done', 'error', 'cancelled'}.contains(event.type) ||
          (event.type == 'progress' &&
              _stageOf(event.data) != 'awaiting_user_decision')) {
        decisions = [];
      }
      task = _applyEvent(task, event);
      // The raw percentage restarts per file (33% → 12%), so the event row
      // would contradict the monotonic progress bar. Rewrite it to the value
      // the task holds after this frame.
      if (event.type == 'progress' && task != null && event.data != null) {
        event.data!['percentage'] = task.progress;
      }
    }

    // Heartbeats only keep the connection alive and carry no state, so they
    // must not enter the event log. The server beats every five seconds:
    // keeping them would add one entry per beat for the whole run.
    final events = List<SseEvent>.of(state.events);
    var appended = false;
    for (final event in parsed) {
      if (event.type == 'heartbeat') continue;
      if (event.type == 'thinking') {
        appended = _appendThinking(events, event) || appended;
        continue;
      }
      if (const {'done', 'error', 'cancelled'}.contains(event.type)) {
        appended = _flushThinking(events, all: true) || appended;
      }
      if (event.type == 'performance_metrics') {
        // The run emits a fresh snapshot every few seconds; keep only the
        // latest so the log does not fill with stale performance rows.
        events.removeWhere((existing) => existing.type == 'performance_metrics');
      }
      if (_hasRecentProgressDuplicate(events, event)) {
        // The same progress frame is re-sent after retries or interleaved
        // with another stage; keep one row.
        continue;
      }
      events.add(event);
      appended = true;
    }
    if (!appended) {
      if (identical(task, state.task) &&
          identical(decisions, state.decisions)) {
        return parsed;
      }
      state = state.copyWith(task: task, decisions: decisions);
      return parsed;
    }

    // Never let a burst of progress/thinking frames evict the model, metrics,
    // test and result rows: drop the oldest noisy frame instead of the tail.
    while (events.length > maxEvents) {
      final index = events.indexWhere(_isEphemeral);
      events.removeAt(index >= 0 ? index : 0);
    }
    state = state.copyWith(events: events, task: task, decisions: decisions);
    return parsed;
  }

  void bindSession(Session session) {
    state = state.copyWith(session: session);
  }

  void bindTask(Task task) {
    state = state.copyWith(task: task);
  }

  void bindModelContext(ModelContext context) {
    state = state.copyWith(
      modelContext: context,
      agent:
          (state.agent ??
                  const Agent(id: 'desktop-agent', name: 'CodingMatrix Agent'))
              .copyWithStatus(currentModel: context.currentModel),
    );
  }

  Future<void> startGeneration({
    required String accessTokenRef,
    required String requirement,
    String? projectName,
    ProviderKeySummary? providerKey,
    String? resumeSessionId,
    bool incremental = false,
    String? projectPath,
    GenerationFlags flags = GenerationFlags.defaults,
  }) async {
    final client = _streamClient;
    if (client == null) {
      throw StateError('Agent stream client is not configured');
    }
    final generation = _generation + 1;
    await disconnect();
    if (!mounted || generation != _generation) return;
    resetStream();
    final taskId = 'local-${DateTime.now().millisecondsSinceEpoch}';
    final sessionId =
        resumeSessionId ?? 'desktop-${DateTime.now().millisecondsSinceEpoch}';
    _activeAccessTokenRef = accessTokenRef;
    _lastRequirement = requirement;
    state = state.copyWith(
      task: Task(
        taskId: taskId,
        sessionId: sessionId,
        status: 'running',
        stage: 'connecting',
      ),
    );
    final Stream<String> stream;
    try {
      stream = await client
          .open(
            accessTokenRef: accessTokenRef,
            requirement: requirement,
            projectName: projectName,
            sessionId: sessionId,
            isResume: resumeSessionId != null,
            enableReview: flags.enableReview,
            enableValidation: flags.enableValidation,
            enableErrorRecovery: flags.enableErrorRecovery,
            enableMemory: flags.enableMemory,
            enableSkills: flags.enableSkills,
            specFirst: flags.specFirst,
            dependencyGraph: flags.dependencyGraph,
            incremental: incremental,
            // The core engine is what implements the incremental adapter; the
            // legacy handler ignores the flag and would rebuild the whole project.
            engine: incremental ? 'core' : null,
            projectPath: projectPath,
            apiKeyToken: providerKey?.isUsable == true
                ? providerKey!.token
                : null,
            providerId: providerKey?.isUsable == true
                ? providerKey!.provider
                : null,
          )
          .timeout(
            const Duration(seconds: 30),
            onTimeout: () =>
                throw AgentStreamException('连接 Agent 超时（30 秒），请确认服务端是否可用后重试'),
          );
    } catch (error) {
      // A superseded attempt stays silent; a current one records the disconnect
      // and rethrows so the caller can tell the user the recovery failed.
      if (!mounted || generation != _generation) return;
      if (state.active) {
        final message = error is AgentStreamException
            ? error.message
            : '连接中断，未收到服务端会话确认。可点击「重新连接」重试。';
        state = state.copyWith(
          task: state.task?.copyWith(
            status: 'disconnected',
            stage: 'disconnected',
            errorJson: <String, dynamic>{'error': message},
          ),
          actionError: message,
          startRejected: true,
        );
      }
      rethrow;
    }
    if (!mounted || generation != _generation) {
      unawaited(stream.listen(null).cancel());
      return;
    }
    _streamSubscription = stream.listen(
      (chunk) {
        if (mounted && generation == _generation) ingestSseChunk(chunk);
      },
      onError: (Object error) {
        if (!mounted || generation != _generation || !state.active) return;
        const message = '连接中断，未收到服务端状态。可点击「重新连接」重试。';
        state = state.copyWith(
          task: state.task?.copyWith(
            status: 'disconnected',
            stage: 'disconnected',
            errorJson: const <String, dynamic>{'error': message},
          ),
          actionError: message,
        );
      },
      onDone: () {
        if (mounted &&
            generation == _generation &&
            state.active &&
            state.task?.status != 'stopping') {
          const message = '实时连接已断开，任务可能仍在服务端运行。可点击「重新连接」恢复进度。';
          state = state.copyWith(
            task: state.task?.copyWith(
              status: 'disconnected',
              stage: 'disconnected',
              errorJson: const <String, dynamic>{'error': message},
            ),
            actionError: message,
          );
        }
      },
    );
    _startReconcileWatchdog(generation);
  }

  // A proxy can keep the SSE response open long after the run actually
  // finished, so the final frame may never reach `onDone`. Polling the
  // persisted session state lets the workbench converge on the server's
  // verdict even when the live stream stalls.
  void _startReconcileWatchdog(int generation) {
    _reconcileTimer?.cancel();
    if (_projectClient == null) return;
    _reconcileTimer = Timer.periodic(reconcileInterval, (_) {
      unawaited(_reconcile(generation));
    });
  }

  void _stopReconcileWatchdog() {
    _reconcileTimer?.cancel();
    _reconcileTimer = null;
  }

  Future<void> _reconcile(int generation) async {
    final client = _projectClient;
    final sessionId = state.task?.sessionId;
    if (!mounted ||
        _reconciling ||
        client == null ||
        sessionId == null ||
        generation != _generation ||
        !state.active ||
        state.task?.status == 'stopping') {
      if (!state.active || state.task?.status == 'stopping') {
        _stopReconcileWatchdog();
      }
      return;
    }
    _reconciling = true;
    try {
      final payload = await client.sessionStatus(sessionId);
      if (!mounted || generation != _generation || !state.active) return;
      final status = (payload['status'] as String?)?.toLowerCase();
      final task = state.task;
      if (task == null) return;
      if (status == 'completed') {
        final filesGenerated = (payload['files_generated'] as num?)?.toInt();
        final result = Map<String, dynamic>.of(task.resultJson);
        if (filesGenerated != null) {
          result['files_generated'] = filesGenerated;
        }
        final outputDir = payload['output_dir'];
        if (outputDir is String && outputDir.isNotEmpty) {
          result['project_path'] = outputDir;
        }
        state = state.copyWith(
          task: task.copyWith(
            status: 'success',
            progress: 100,
            stage: 'complete',
            resultJson: result,
          ),
          clearActionError: true,
          startRejected: false,
        );
        _finishReconciledStream();
      } else if (status == 'failed') {
        final message =
            payload['error_message'] as String? ?? '任务在服务端执行失败';
        state = state.copyWith(
          task: task.copyWith(
            status: 'failed',
            stage: 'failed',
            progress: 100,
            errorJson: <String, dynamic>{'error': message},
          ),
          actionError: message,
        );
        _finishReconciledStream();
      } else if (status == 'cancelled') {
        state = state.copyWith(
          task: task.copyWith(
            status: 'cancelled',
            stage: 'cancelled',
            progress: 100,
          ),
        );
        _finishReconciledStream();
      }
      // Any other status (running/pending) means the live stream is still the
      // source of truth; leave its progress untouched.
    } catch (_) {
      // A transient failure must not disturb the live run; the next tick and
      // the reconnect action both retry against the server.
    } finally {
      _reconciling = false;
    }
  }

  void _finishReconciledStream() {
    _stopReconcileWatchdog();
    final subscription = _streamSubscription;
    _streamSubscription = null;
    if (subscription != null) {
      unawaited(subscription.cancel());
    }
  }

  Future<void> stopGeneration({bool markCancelled = true}) async {
    if (!state.active || state.task?.status == 'stopping') return;
    final activeTask = state.task;
    final accessTokenRef = _activeAccessTokenRef;
    final sessionId = activeTask?.sessionId;
    final generation = ++_generation;
    state = state.copyWith(
      task: activeTask?.copyWith(status: 'stopping', stage: 'stopping'),
      clearActionError: true,
    );
    final subscription = _streamSubscription;
    _streamSubscription = null;
    try {
      await subscription?.cancel();
    } catch (_) {
      // A broken stream can fail to cancel; the server stop below still runs.
    }
    try {
      if (activeTask != null &&
          accessTokenRef != null &&
          sessionId != null &&
          _streamClient != null) {
        await _streamClient.stop(
          accessTokenRef: accessTokenRef,
          sessionId: sessionId,
        );
      }
      if (mounted && generation == _generation && markCancelled) {
        state = state.copyWith(
          task: state.task?.copyWith(status: 'cancelled', stage: 'cancelled'),
          decisions: [],
        );
      }
    } catch (_) {
      if (mounted && generation == _generation) {
        state = state.copyWith(
          task: state.task?.copyWith(
            status: 'disconnected',
            stage: 'disconnected',
          ),
          actionError: '停止结果未确认，请重试或检查服务端任务',
        );
      }
    }
  }

  Future<void> submitDecisions(Map<String, String> choices) async {
    final sessionId = state.task?.sessionId;
    if (sessionId == null ||
        _projectClient == null ||
        state.decisionBusy ||
        state.decisions.isEmpty) {
      return;
    }
    if (state.decisions.any(
      (question) => !question.options.any(
        (option) => option['label'] == choices[question.id],
      ),
    )) {
      state = state.copyWith(actionError: '请为每个决策选择有效选项');
      return;
    }
    final generation = _generation;
    final version = _decisionVersion;
    state = state.copyWith(decisionBusy: true, clearActionError: true);
    try {
      await _projectClient.decide(sessionId, choices);
      if (mounted &&
          generation == _generation &&
          version == _decisionVersion &&
          state.decisions.isNotEmpty) {
        state = state.copyWith(
          decisions: [],
          task: state.task?.copyWith(status: 'running', stage: 'running'),
        );
      }
    } catch (_) {
      if (mounted && generation == _generation) {
        state = state.copyWith(actionError: '决策未被确认，等待可能已超时；请查看任务进度');
      }
    } finally {
      if (mounted && generation == _generation) {
        state = state.copyWith(decisionBusy: false);
      }
    }
  }

  Future<void> disconnect() async {
    _generation++;
    _stopReconcileWatchdog();
    final subscription = _streamSubscription;
    _streamSubscription = null;
    _activeAccessTokenRef = null;
    try {
      await subscription?.cancel();
    } catch (_) {
      // A broken stream can fail to cancel; there is nothing else to recover.
    }
  }

  void resetStream() {
    _parser.reset();
    _decisionVersion++;
    _thinkingBuffer.clear();
    _thinkingAgent = null;
    state = WorkbenchState(
      agent: state.agent,
      modelContext: state.modelContext,
    );
  }

  Future<void> reconnect() async {
    final sessionId = state.task?.sessionId;
    final accessTokenRef = _activeAccessTokenRef;
    final requirement = _lastRequirement;
    if (sessionId == null || accessTokenRef == null || requirement == null) {
      throw StateError('缺少会话信息，无法重新连接');
    }
    await startGeneration(
      accessTokenRef: accessTokenRef,
      requirement: requirement,
      resumeSessionId: sessionId,
    );
  }

  @override
  void dispose() {
    _generation++;
    _stopReconcileWatchdog();
    final subscription = _streamSubscription;
    _streamSubscription = null;
    if (subscription != null) {
      unawaited(subscription.cancel());
    }
    super.dispose();
  }

  Task? _applyEvent(Task? task, SseEvent event) {
    if (task == null) {
      return task;
    }
    switch (event.type) {
      case 'critical_decisions':
        return task.copyWith(
          status: 'awaitingDecision',
          sessionId: event.data?['session_id'] as String? ?? task.sessionId,
        );
      case 'progress':
        // `step: completed` is emitted once per generated file and carries a
        // `file_path`; the whole run finishes on the separate `done` event.
        // Normalize it so the stage chip reads "文件生成完成" instead of
        // claiming the run is done while progress is still e.g. 14%.
        var stage = _stageOf(event.data);
        if (stage == 'completed') {
          stage = 'file_generated';
        }
        var nextStage = task.stage;
        if (stage != null) {
          final currentRank = _stageRanks[task.stage];
          final incomingRank = _stageRanks[stage];
          // Unknown stages advance once and then hold their place; known stages
          // only move forward, so a per-file restart cannot rewind the chip.
          final rank =
              incomingRank ?? (currentRank == null ? 0 : currentRank + 1);
          if (task.stage == null ||
              currentRank == null ||
              rank >= currentRank) {
            nextStage = stage;
          }
        }
        final incomingPercent = _percentOf(event.data);
        final progress =
            incomingPercent == null || incomingPercent <= task.progress
            ? task.progress
            : incomingPercent;
        return task.copyWith(
          sessionId: event.data?['session_id'] as String? ?? task.sessionId,
          status: stage == 'awaiting_user_decision'
              ? 'awaitingDecision'
              : 'running',
          progress: progress,
          stage: nextStage ?? 'running',
        );
      case 'done':
        return task.copyWith(
          status: 'success',
          progress: 100,
          stage: 'complete',
          resultJson: event.data ?? task.resultJson,
        );
      case 'error':
        return task.copyWith(
          status: 'failed',
          stage: 'failed',
          errorJson: event.data ?? task.errorJson,
        );
      case 'cancelled':
        return task.copyWith(status: 'cancelled', stage: 'cancelled');
      default:
        return task;
    }
  }
}

extension on Agent {
  Agent copyWithStatus({String? status, String? currentModel}) {
    return Agent(
      id: id,
      name: name,
      status: status ?? this.status,
      currentModel: currentModel ?? this.currentModel,
    );
  }
}

final workbenchControllerProvider =
    StateNotifierProvider<WorkbenchController, WorkbenchState>((ref) {
      ref.watch(
        authControllerProvider.select((auth) => auth.session?.username),
      );
      return WorkbenchController(
        projectClient: AgentProjectClient(
          ref.watch(authenticatedClientProvider),
        ),
        streamClient: AgentStreamClient(
          baseUrl: ref.watch(cloudAuthClientProvider).baseUrl,
          httpClient: ref.watch(authenticatedClientProvider),
          credentialStore: ref.watch(credentialStoreProvider),
        ),
      );
    });
