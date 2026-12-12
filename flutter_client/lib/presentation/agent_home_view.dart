import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart';

import '../application/agent_session_providers.dart';
import '../application/auth_controller.dart';
import '../application/generation_flags_controller.dart';
import '../application/provider_key_controller.dart';
import '../application/workbench_controller.dart';
import '../domain/models/generation_flags.dart';
import '../domain/models/unified_models.dart';
import '../infrastructure/sse/sse_parser.dart';
import 'account_overlays.dart';
import 'agent_decision_page.dart';
import 'model_service_hint.dart';
import 'project_files_page.dart';

/// The Agent workbench body: prompt input, generation switches, task overview
/// and the live event stream. Rendered by the workbench shell as the `agent`
/// capability.
class AgentHomeView extends ConsumerStatefulWidget {
  const AgentHomeView({super.key});

  @override
  ConsumerState<AgentHomeView> createState() => _AgentHomeViewState();
}

class _AgentHomeViewState extends ConsumerState<AgentHomeView> {
  final _requirementController = TextEditingController();
  final _requirementFocusNode = FocusNode();
  final _projectNameController = TextEditingController();
  final _scrollController = ScrollController();
  final _overviewKey = GlobalKey();
  bool _reconnecting = false;
  // True while a start request is in flight (including the provider-key probe
  // that runs before the first submit). Without this the button looked inert on
  // the first tap, so users tapped again and fired a second submit.
  bool _submitting = false;
  String? _requirementError;
  bool _requirementEmpty = true;

  @override
  void dispose() {
    _requirementController.dispose();
    _requirementFocusNode.dispose();
    _projectNameController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  void _resetAccount() {
    closeAccountOverlays(context);
    _requirementController.clear();
    _requirementError = null;
    _requirementEmpty = true;
    _projectNameController.clear();
  }

  Future<void> _startGeneration(AuthState auth) async {
    if (_submitting) return;
    final requirement = _requirementController.text.trim();
    final tokenRef = auth.session?.accessTokenRef;
    if (requirement.isEmpty) {
      // A161: an empty requirement used to return silently, so the button looked
      // broken. Surface the same inline required message A159 uses and focus the
      // field so the user knows exactly what to fill in.
      setState(() => _requirementError = '请输入任务描述');
      _requirementFocusNode.requestFocus();
      return;
    }
    if (_requirementError != null) {
      setState(() => _requirementError = null);
    }
    if (tokenRef == null) {
      return;
    }
    _hideKeyboard();
    setState(() => _submitting = true);
    // Take the switches now: a mid-generation change must not alter this run.
    final flags = ref.read(generationFlagsControllerProvider);
    // A finished run left a project behind, so this requirement modifies it
    // instead of starting from scratch. A cancelled run was cleaned up, so it
    // must start over even though it still reports a project path.
    final workbench = ref.read(workbenchControllerProvider);
    final projectPath = workbench.task?.status == 'success'
        ? workbench.projectPath
        : null;
    final projectName = _projectNameController.text.trim();
    try {
      var keyState = ref.read(providerKeyControllerProvider);
      if (keyState.selected == null && keyState.items.isEmpty) {
        await ref.read(providerKeyControllerProvider.notifier).load();
        if (!mounted) return;
        keyState = ref.read(providerKeyControllerProvider);
      }
      await ref
          .read(workbenchControllerProvider.notifier)
          .startGeneration(
            accessTokenRef: tokenRef,
            requirement: requirement,
            projectName: projectName.isEmpty ? null : projectName,
            providerKey: keyState.selected,
            incremental: projectPath != null,
            projectPath: projectPath,
            flags: flags,
          );
    } catch (_) {
      // The controller already recorded the disconnect it must report; the
      // fire-and-forget button flow must not leak an unhandled async error.
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  void _hideKeyboard() {
    FocusScope.of(context).unfocus();
    unawaited(SystemChannels.textInput.invokeMethod<void>('TextInput.hide'));
  }

  void _onRequirementChanged(String value) {
    final isEmpty = value.trim().isEmpty;
    // Clear the required hint as soon as the user types something valid, and
    // keep the start button's greyed state in sync with the field.
    final clearError = _requirementError != null && !isEmpty;
    if (!clearError && isEmpty == _requirementEmpty) return;
    setState(() {
      _requirementEmpty = isEmpty;
      if (!isEmpty) _requirementError = null;
    });
  }

  Future<void> _reconnect() async {
    if (_reconnecting) return;
    final sessionId = ref.read(workbenchControllerProvider).task?.sessionId;
    if (sessionId == null) return;
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _reconnecting = true);
    messenger.showSnackBar(
      const SnackBar(content: Text('正在重连…'), duration: Duration(seconds: 2)),
    );
    try {
      final session = await ref
          .read(agentSessionClientProvider)
          .detail(sessionId);
      if (!mounted) return;
      if (!session.reconnectable) {
        messenger.showSnackBar(
          const SnackBar(content: Text('任务已结束或当前进程无可重连任务')),
        );
        return;
      }
      await ref.read(workbenchControllerProvider.notifier).reconnect();
    } catch (error) {
      if (!mounted) return;
      messenger.showSnackBar(SnackBar(content: Text('重新连接失败：$error')));
    } finally {
      if (mounted) setState(() => _reconnecting = false);
    }
  }

  void _revealProgress() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      final target = _overviewKey.currentContext;
      if (target == null) return;
      unawaited(
        Scrollable.ensureVisible(
          target,
          alignment: 1,
          duration: const Duration(milliseconds: 280),
          curve: Curves.easeOutCubic,
        ),
      );
    });
  }

  Future<void> _confirmStop() async {
    final workbench = ref.read(workbenchControllerProvider);
    final taskId = workbench.task?.taskId;
    final hasServerSession = workbench.session != null;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(hasServerSession ? '停止并清理项目文件？' : '停止本次连接？'),
        content: Text(
          hasServerSession
              ? '此操作会停止服务端任务并删除已生成的项目文件。退出登录仅断开本地连接。'
              : '服务端尚未确认会话，本次生成还没有项目文件。停止只会取消本地等待的连接。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('继续任务'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(hasServerSession ? '停止并清理' : '停止连接'),
          ),
        ],
      ),
    );
    if (mounted &&
        confirmed == true &&
        ref.read(workbenchControllerProvider).task?.taskId == taskId) {
      await ref.read(workbenchControllerProvider.notifier).stopGeneration();
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(
      authControllerProvider.select((s) => s.session?.username),
      (_, __) => _resetAccount(),
    );
    ref.listen(apiBaseUrlProvider, (_, __) => _resetAccount());
    ref.listen(workbenchControllerProvider.select((value) => value.active), (
      wasActive,
      isActive,
    ) {
      if (isActive && wasActive != true) _revealProgress();
    });
    final auth = ref.watch(authControllerProvider);
    final workbench = ref.watch(workbenchControllerProvider);
    final task = workbench.task;

    return Padding(
      padding: const EdgeInsets.all(16),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final compact =
              constraints.maxWidth < 720 || constraints.maxHeight < 600;
          final overview = _OverviewCard(
            key: _overviewKey,
            workbench: workbench,
            task: task,
            scrollable: !compact,
          );
          final isRunning = workbench.active;
          final taskHasReason =
              task?.errorJson['error'] is String &&
              (task!.errorJson['error'] as String).trim().isNotEmpty;
          // A start rejected before the server confirmed the session (for
          // example HTTP 507 disk space) never created a task, so reconnecting
          // is impossible and the failure must offer a real retry instead of
          // only a one-line reason.
          final unconfirmedStartFailure =
              workbench.actionError != null && workbench.startRejected;
          final events = _EventsCard(
            events: workbench.events,
            task: task,
            startFailed: unconfirmedStartFailure,
          );
          final actions = Wrap(
            spacing: 12,
            children: [
              if (workbench.decisions.isNotEmpty)
                FilledButton(
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (_) => const AgentDecisionPage(),
                    ),
                  ),
                  child: const Text('处理架构决策'),
                ),
              if (workbench.projectPath != null)
                OutlinedButton(
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (_) => ProjectFilesPage(
                        project: workbench.projectPath!,
                        createdAt: workbench.task?.createdAt,
                      ),
                    ),
                  ),
                  child: const Text('查看项目文件'),
                ),
              if (task?.status == 'disconnected' && !unconfirmedStartFailure)
                FilledButton.icon(
                  key: const Key('agentReconnectButton'),
                  onPressed: _reconnecting ? null : _reconnect,
                  icon: _reconnecting
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.refresh),
                  label: Text(_reconnecting ? '正在重连…' : '重新连接'),
                ),
              if (workbench.actionError != null &&
                  (!taskHasReason || unconfirmedStartFailure))
                ModelServiceHint(
                  error: workbench.actionError!,
                  retryable: true,
                  onRetry: unconfirmedStartFailure
                      ? () => _startGeneration(auth)
                      : _reconnect,
                ),
              if (workbench.actionError == null &&
                  task?.status == 'disconnected')
                const Text('实时连接已断开，任务可能仍在服务端运行。可点击「重新连接」恢复进度。'),
            ],
          );
          final heading = Text(
            workbench.agent?.name ?? 'CodingMatrix Agent',
            style: Theme.of(context).textTheme.headlineSmall,
          );

          if (compact) {
            return SingleChildScrollView(
              key: const Key('agentHomeCompactScroll'),
              controller: _scrollController,
              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  heading,
                  const SizedBox(height: 16),
                  _PromptCard(
                    controller: _requirementController,
                    focusNode: _requirementFocusNode,
                    projectNameController: _projectNameController,
                    task: task,
                    requirementError: _requirementError,
                    requirementEmpty: _requirementEmpty,
                    onRequirementChanged: _onRequirementChanged,
                    isRunning: isRunning,
                    submitting: _submitting,
                    startRejected: unconfirmedStartFailure,
                    onStart: () => _startGeneration(auth),
                    onStop: _confirmStop,
                  ),
                  const SizedBox(height: 16),
                  actions,
                  const SizedBox(height: 16),
                  SizedBox(height: 320, child: events),
                  const SizedBox(height: 16),
                  overview,
                ],
              ),
            );
          }

          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              heading,
              const SizedBox(height: 16),
              _PromptCard(
                controller: _requirementController,
                focusNode: _requirementFocusNode,
                projectNameController: _projectNameController,
                task: task,
                requirementError: _requirementError,
                requirementEmpty: _requirementEmpty,
                onRequirementChanged: _onRequirementChanged,
                isRunning: isRunning,
                submitting: _submitting,
                startRejected: unconfirmedStartFailure,
                onStart: () => _startGeneration(auth),
                onStop: _confirmStop,
              ),
              const SizedBox(height: 16),
              actions,
              Expanded(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SizedBox(width: 300, child: overview),
                    const SizedBox(width: 16),
                    Expanded(child: events),
                  ],
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

class _PromptCard extends StatelessWidget {
  const _PromptCard({
    required this.controller,
    required this.focusNode,
    required this.projectNameController,
    required this.task,
    required this.requirementError,
    required this.requirementEmpty,
    required this.onRequirementChanged,
    required this.isRunning,
    required this.submitting,
    this.startRejected = false,
    required this.onStart,
    required this.onStop,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final TextEditingController projectNameController;
  final Task? task;
  final String? requirementError;
  final bool requirementEmpty;
  final ValueChanged<String> onRequirementChanged;
  final bool isRunning;
  final bool submitting;
  final bool startRejected;
  final VoidCallback onStart;
  final VoidCallback onStop;

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(
                    child: Semantics(
                      label: '任务需求',
                      hint: '输入要交给 Agent 完成的任务',
                      textField: true,
                      child: TextField(
                        key: const Key('requirementField'),
                        controller: controller,
                        focusNode: focusNode,
                        minLines: 1,
                        maxLines: 3,
                        onChanged: onRequirementChanged,
                        decoration: InputDecoration(
                          labelText: '告诉 Agent 你要完成什么',
                          hintText: '例如：创建一个带登录页的 Flutter 应用',
                          prefixIcon: const Icon(Icons.edit_note_outlined),
                          errorText: requirementError,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  isRunning
                      ? OutlinedButton.icon(
                          key: const Key('stopGenerationButton'),
                          onPressed: onStop,
                          icon: const Icon(Icons.stop_circle_outlined),
                          label: const Text('停止'),
                        )
                      : Opacity(
                          // A161: grey the button while the requirement is empty,
                          // yet keep it tappable so the tap still explains why.
                          opacity: requirementEmpty && !submitting ? 0.5 : 1,
                          child: FilledButton.icon(
                            key: const Key('startGenerationButton'),
                            // Keep the button tappable while submitting so the
                            // guard can explain the wait instead of looking dead.
                            onPressed: submitting ? null : onStart,
                            icon: submitting
                                ? const SizedBox(
                                    width: 18,
                                    height: 18,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  )
                                : const Icon(Icons.play_arrow_rounded),
                            label: Text(submitting ? '正在提交…' : '开始'),
                          ),
                        ),
                ],
              ),
            ),
            // The idle strip used to render an empty status/ID/progress card
            // with a lone "尚未分配" line. Only show the run card once a task
            // exists, so the composer stays compact before the first run.
            if (task != null) ...[
              const SizedBox(height: 10),
              _RunStatusStrip(task: task, showFailure: !startRejected),
            ],
            const SizedBox(height: 10),
            Semantics(
              label: '项目名称',
              hint: '可选，输入英文项目名，留空自动生成',
              textField: true,
              child: TextField(
                key: const Key('projectNameField'),
                controller: projectNameController,
                maxLength: 50,
                decoration: const InputDecoration(
                  labelText: '项目名称（可选）',
                  hintText: '例如：my_flutter_app',
                  prefixIcon: Icon(Icons.folder_outlined),
                  counterText: '',
                ),
              ),
            ),
            const SizedBox(height: 10),
            const _GenerationFlagsPanel(),
          ],
        ),
      ),
    );
  }
}

/// Python's default repr leaks module paths and memory addresses into the
/// stream, e.g. `<app.agent.backend_engineer.BackendEngineer object at 0x7f…>`.
/// Keep the class name so the log stays readable.
String _cleanObjectRef(String value) {
  return value.replaceAllMapped(
    RegExp(r'<([\w.]+) object at 0x[0-9a-fA-F]+>'),
    (match) => match.group(1)!.split('.').last,
  );
}

// ReAct tool calls are emitted as raw JSON inside the model's thinking stream,
// e.g. `{"tool": "list_files", "params": {"directory": "."}}`. Never show that
// payload to the user: strip the JSON and keep the natural-language reasoning.
final _toolCallMarker = RegExp(
  r'"?\b(tool|params)\b"?\s*:',
  caseSensitive: false,
);

bool _hasToolCallFragment(String value) => _toolCallMarker.hasMatch(value);

/// Removes complete and truncated tool-call JSON from a thinking message.
String _cleanThinkingText(String value) {
  var text = value;
  // Complete tool-call objects (params may contain nested braces).
  text = text.replaceAll(
    RegExp(
      r'\{\s*"tool"\s*:\s*"(?:[^"\\]|\\.)*"\s*,\s*"params"\s*:\s*\{.*?\}\s*\}',
      dotAll: true,
    ),
    '',
  );
  // Truncated fragments: drop everything from the first tool/params marker.
  final marker = _toolCallMarker.firstMatch(text);
  if (marker != null) {
    text = text.substring(0, marker.start);
  }
  text = text.replaceAll(RegExp(r'[{}"\[\]]'), ' ');
  text = text.replaceAll(RegExp(r'\s+'), ' ').trim();
  return text.replaceAll(RegExp(r'^[\s,;:]+|[\s,;:]+$'), '');
}

/// Builds a readable, Chinese-labelled summary for a collapsed tool-call card.
String _toolCallDetail(String value) {
  final tool = RegExp(
    r'"tool"\s*:\s*"([^"]*)"',
    caseSensitive: false,
  ).firstMatch(value)?.group(1)?.trim();
  final rawParams = RegExp(
    r'"params"\s*:\s*\{(.*?)\}',
    dotAll: true,
    caseSensitive: false,
  ).firstMatch(value)?.group(1)?.trim();
  final params = rawParams
      ?.replaceAll(RegExp(r'"\s*:\s*"'), '=')
      .replaceAll('"', '')
      .replaceAll(RegExp(r'\s*,\s*'), '，')
      .trim();
  final lines = <String>[
    // 保留工具英文原名（如 list_files），便于与后端日志/文档对照。
    if (tool != null && tool.isNotEmpty) '工具: $tool',
    if (params != null && params.isNotEmpty) '参数: $params',
  ];
  return lines.isEmpty ? '工具调用内容不完整，已折叠' : lines.join('\n');
}

const _agentRoleLabels = <String, String>{
  'Architect': '架构师',
  'BackendEngineer': '后端工程师',
  'FrontendEngineer': '前端工程师',
  'CodeReviewer': '代码审查员',
  'AIReviewer': 'AI 审查员',
};

/// Streaming thinking arrives as token fragments; the controller joins
/// consecutive fragments already. Put each sentence on its own line so a long
/// reasoning block reads as paragraphs instead of an unwrapped run-on.
String _paragraphize(String value) {
  return value
      .replaceAllMapped(
        RegExp(r'([。！？!?；;])\s*'),
        (match) => '${match.group(1)}\n',
      )
      .trimRight();
}

/// The event log renders every frame, but many payloads are internal JSON
/// objects. Turn each known type into one readable line and never fall back to
/// dumping the raw JSON body.
String _eventLabel(SseEvent event, {Object? finalFiles}) {
  final data = event.data;
  String? text;
  if (event.type == 'progress') {
    var stage = data?['step'] ?? data?['phase'] ?? data?['stage'];
    if (stage == 'completed' && data?['file_path'] is String) {
      stage = 'file_generated';
    }
    final percent = data?['percentage'] ?? data?['progress'];
    text = [
      '进度',
      if (stage is String && stage.isNotEmpty) _stageLabel(stage),
      if (percent is num) '${percent.toInt()}%',
    ].join(' · ');
  } else if (event.type == 'log') {
    final message = data?['message'] ?? data?['value'];
    if (message is String && message.isNotEmpty) {
      text = _cleanObjectRef(message);
    }
  } else if (event.type == 'message') {
    text = _cleanObjectRef(event.raw);
  } else if (event.type == 'error') {
    final message = data?['error'] ?? data?['message'];
    if (message is String && message.isNotEmpty) {
      text = '失败：${_cleanObjectRef(message)}';
    }
  } else if (event.type == 'model_info') {
    final model = data?['model'];
    final agent = data?['agent'];
    final cleaned = agent is String ? _cleanObjectRef(agent) : '';
    text = [
      '模型',
      if (model is String && model.isNotEmpty) model,
      if (cleaned.isNotEmpty) _agentRoleLabels[cleaned] ?? cleaned,
    ].join(' · ');
  } else if (event.type == 'performance_metrics') {
    final cost = data?['cost'];
    final totalTokens = cost is Map
        ? cost['total_tokens']
        : data?['total_tokens'];
    final completionTokens = cost is Map
        ? cost['completion_tokens']
        : data?['completion_tokens'];
    final totalCost = cost is Map
        ? cost['total_cost_usd']
        : data?['total_cost_usd'];
    final calls = data?['llm_calls'];
    // Prefer the final "done" count when known: the periodic snapshot can be
    // taken before the last file (e.g. scaffold artifacts) is written, so its
    // files_generated lags the true total.
    final files = finalFiles ?? data?['files_generated'];
    final duration = data?['total_duration'];
    text = [
      '性能',
      if (files is num) '${files.toInt()} 个文件',
      if (duration is num) '${duration.toStringAsFixed(1)}s',
      if (calls is num) '${calls.toInt()} 次调用',
      if (totalTokens is num) '${totalTokens.toInt()} tokens',
      if (completionTokens is num && totalTokens is! num)
        '${completionTokens.toInt()} tokens',
      if (totalCost is num) '\$${totalCost.toStringAsFixed(4)}',
    ].join(' · ');
  } else if (event.type == 'thinking') {
    final message = data?['message'];
    if (message is String && message.isNotEmpty) {
      if (_hasToolCallFragment(message)) {
        // Raw tool-call JSON is collapsed into a detail card by the tile.
        text = '思考 · 工具调用详情';
      } else {
        final cleaned = _cleanThinkingText(message);
        text = cleaned.isEmpty
            ? '思考'
            : '思考 · ${_paragraphize(_cleanObjectRef(cleaned))}';
      }
    }
  } else if (event.type == 'react_tool_call') {
    final tool = data?['tool'];
    text = [
      '调用工具',
      if (tool is String && tool.isNotEmpty) tool.replaceAll('_', ' '),
    ].join(' · ');
  } else if (event.type == 'react_tool_result') {
    final tool = data?['tool'];
    final message = data?['message'];
    text = [
      '工具结果',
      if (tool is String && tool.isNotEmpty) tool.replaceAll('_', ' '),
      if (message is String && message.isNotEmpty) _cleanObjectRef(message),
    ].join(' · ');
  } else if (event.type.startsWith('react_')) {
    // Unknown ReAct internals must never leak their raw type name.
    text = '事件';
  } else if (event.type == 'warning') {
    final message = data?['message'];
    if (message is String && message.isNotEmpty) {
      text = '警告 · ${_cleanObjectRef(message)}';
    }
  } else if (event.type == 'step_detail') {
    final description = data?['description'];
    final category = data?['category'];
    if (description is String && description.isNotEmpty) {
      text = [
        if (category is String && category.isNotEmpty) category,
        description,
      ].join(' · ');
    }
  } else if (event.type == 'test_results') {
    final summary = data?['summary'];
    if (summary is Map) {
      final passed = summary['passed'];
      final failed = summary['failed'];
      text = [
        '测试',
        if (passed is num) '通过 ${passed.toInt()}',
        if (failed is num) '失败 ${failed.toInt()}',
      ].join(' · ');
    }
  } else if (event.type == 'validation_results') {
    text = data?['passed'] == true ? '验证通过' : '验证未通过';
  } else if (event.type == 'cost_update') {
    final cost = data?['total_cost_usd'] ?? data?['cost'];
    text = cost is num ? '成本 · \$${cost.toStringAsFixed(4)}' : '成本更新';
  } else if (event.type == 'done') {
    final files = data?['total_files_created'];
    text = files is num ? '完成 · 已生成 ${files.toInt()} 个文件' : '完成';
  } else if (event.type == 'pipeline_mode') {
    // 事件体是结构化字段（engine/incremental/tools/skills_injected），
    // 直接拼中文摘要，避免把 pipeline_mode、legacy 这类原始键名/枚举
    // 展示给用户。
    final engine = data?['engine'];
    final incremental = data?['incremental'] == true;
    final tools = data?['tools'];
    final skillsInjected = data?['skills_injected'];
    final enableSkills = data?['enable_skills'] != false;
    text = [
      '生成模式',
      if (engine is String && engine.isNotEmpty)
        engine == 'core' ? '核心引擎' : '传统引擎',
      incremental ? '模式 增量' : '模式 新建',
      if (tools is String && tools.isNotEmpty)
        '工具 ${tools == 'frozen' ? '冻结后直写' : '探索模式'}',
      if (enableSkills && skillsInjected is bool)
        'Skill ${skillsInjected ? '已注入' : '未匹配'}',
    ].join(' · ');
  } else if (data != null &&
      (event.type == 'file' || event.type == 'file_diff')) {
    final path = data['path'];
    if (path is String && path.isNotEmpty) {
      final operation = data['operation'];
      final size = data['file_size_human'];
      text = [
        event.type,
        path,
        if (operation is String && operation.isNotEmpty) operation,
        if (size is String && size.isNotEmpty) size,
      ].join(' · ');
    }
  }
  if (text == null) {
    final summary = data?['message'] ?? data?['description'] ?? data?['label'];
    text = summary is String && summary.isNotEmpty
        ? '${event.type} · ${_cleanObjectRef(summary)}'
        : event.type;
  }
  const limit = 2000;
  if (text.length <= limit) return text;
  return '${text.substring(0, limit)}…（已截断 ${text.length - limit} 字符）';
}

/// The log auto-scrolls to the newest frame, so the early model banner and the
/// final metrics scroll out of view quickly. Pin the latest of each above the
/// live list while keeping them in the history below.
Object? _finalFilesFrom(List<SseEvent> events) {
  for (var index = events.length - 1; index >= 0; index--) {
    if (events[index].type == 'done') {
      return events[index].data?['total_files_created'];
    }
  }
  return null;
}

List<String> _eventHighlights(List<SseEvent> events, {Object? finalFiles}) {
  SseEvent? latest(String type) {
    for (var index = events.length - 1; index >= 0; index--) {
      if (events[index].type == type) return events[index];
    }
    return null;
  }

  final model = latest('model_info');
  final metrics = latest('performance_metrics');
  return [
    if (model != null) _eventLabel(model),
    if (metrics != null) _eventLabel(metrics, finalFiles: finalFiles),
  ];
}

class _GenerationFlagsPanel extends ConsumerStatefulWidget {
  const _GenerationFlagsPanel();

  @override
  ConsumerState<_GenerationFlagsPanel> createState() =>
      _GenerationFlagsPanelState();
}

class _GenerationFlagsPanelState extends ConsumerState<_GenerationFlagsPanel> {
  static const _labels = <GenerationFlag, String>{
    GenerationFlag.review: '代码审查',
    GenerationFlag.validation: '结果校验',
    GenerationFlag.errorRecovery: '错误恢复',
    GenerationFlag.memory: '记忆',
    GenerationFlag.skills: 'Skills 技能',
    GenerationFlag.specFirst: '先写规格',
    GenerationFlag.dependencyGraph: '依赖图',
  };

  final _flagsWrapKey = GlobalKey();
  bool _expanded = false;

  /// Seven switches split 3 + 2 + 2 so no row leaves an orphan chip on the
  /// right edge; every row stretches to the full width.
  static const _flagRows = <List<GenerationFlag>>[
    [
      GenerationFlag.review,
      GenerationFlag.validation,
      GenerationFlag.errorRecovery,
    ],
    [GenerationFlag.memory, GenerationFlag.skills],
    [GenerationFlag.specFirst, GenerationFlag.dependencyGraph],
  ];

  @override
  Widget build(BuildContext context) {
    final flags = ref.watch(generationFlagsControllerProvider);
    return NotificationListener<SizeChangedLayoutNotification>(
      onNotification: (_) {
        if (_expanded) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            final target = _flagsWrapKey.currentContext;
            if (mounted && target != null) {
              Scrollable.ensureVisible(target, alignment: 1);
            }
          });
        }
        return true;
      },
      child: SizeChangedLayoutNotifier(
        child: Theme(
          data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
          child: ExpansionTile(
            key: const Key('generationFlagsPanel'),
            initiallyExpanded: false,
            clipBehavior: Clip.none,
            tilePadding: EdgeInsets.zero,
            childrenPadding: const EdgeInsets.only(bottom: 8),
            onExpansionChanged: (expanded) => _expanded = expanded,
            leading: const Icon(Icons.tune, size: 20),
            title: Row(
              children: [
                Flexible(
                  child: Text(
                    '生成选项 · 已启用 ${flags.enabledCount}/7',
                    style: Theme.of(context).textTheme.titleSmall
                        ?.copyWith(fontWeight: FontWeight.w600),
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: Theme.of(context).colorScheme.primary
                        .withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    '可调整',
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: Theme.of(context).colorScheme.primary,
                    ),
                  ),
                ),
              ],
            ),
            subtitle: const Text('点按展开或收起 7 项生成能力'),
            children: [
              Align(
                alignment: Alignment.centerLeft,
                child: Column(
                  key: _flagsWrapKey,
                  children: [
                    for (final row in _flagRows)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Row(
                          children: [
                            for (
                              var index = 0;
                              index < row.length;
                              index++
                            ) ...[
                              if (index > 0) const SizedBox(width: 8),
                              Expanded(
                                child: _flagChip(
                                  row[index],
                                  _labels[row[index]]!,
                                  flags,
                                  ref,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _flagChip(
    GenerationFlag flag,
    String label,
    GenerationFlags flags,
    WidgetRef ref,
  ) {
    final selected = switch (flag) {
      GenerationFlag.review => flags.enableReview,
      GenerationFlag.validation => flags.enableValidation,
      GenerationFlag.errorRecovery => flags.enableErrorRecovery,
      GenerationFlag.memory => flags.enableMemory,
      GenerationFlag.skills => flags.enableSkills,
      GenerationFlag.specFirst => flags.specFirst,
      GenerationFlag.dependencyGraph => flags.dependencyGraph,
    };
    void toggle() =>
        ref.read(generationFlagsControllerProvider.notifier).toggle(flag);
    return Semantics(
      key: Key('generationFlag_${flag.name}'),
      container: true,
      button: true,
      enabled: true,
      checked: selected,
      label: label,
      hint: selected ? '已启用，点按停用' : '未启用，点按启用',
      onTap: toggle,
      child: ExcludeSemantics(
        child: FilterChip(
          label: Text(label),
          selected: selected,
          onSelected: (_) => toggle(),
          visualDensity: VisualDensity.compact,
          materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
      ),
    );
  }
}

String _statusLabel(String status) {
  return switch (status) {
    'running' => '运行中',
    'awaitingDecision' => '等待决策',
    'stopping' => '停止中',
    'disconnected' => '连接断开',
    'success' => '已完成',
    'failed' => '失败',
    'cancelled' => '已停止',
    _ => '尚未开始',
  };
}

/// Mirrors `app/agent/orchestrator_progress.py` PROGRESS_LABELS so raw stage
/// identifiers never leak into the Chinese UI. Unknown values pass through.
const _stageLabels = <String, String>{
  'connecting': '连接中',
  'initializing': '初始化',
  'context_initialized': '上下文初始化完成',
  'mcp_tools_loaded': 'MCP 工具已加载',
  'analyzing': '分析需求',
  'evaluation': '评估项目',
  'running_tests': '运行测试',
  'analyzing_complexity': '分析项目复杂度',
  'assigning_models': '分配 AI 模型',
  'initializing_roles': '初始化专家角色',
  'cost_estimation': '预估生成成本',
  'dependency_graph': '构建文件依赖关系',
  'dependency_graph_built': '依赖关系构建完成',
  'dynamic_topology_start': '分析动态拓扑',
  'dynamic_topology_complete': '动态拓扑完成',
  'architecture_design': '架构设计',
  'specs_completed': '规格生成完成',
  'specs_failed': '规格生成失败',
  'start': '开始生成文件',
  'generating_file': '正在生成文件',
  'file_generated': '文件生成完成',
  'skipping_existing_file': '跳过已存在文件',
  'generating_layer': '正在生成分层文件',
  'starting_layer': '开始生成分层文件',
  'config_generated': '配置生成完成',
  'config_skipped': '跳过配置生成',
  'types_generated': '类型定义生成完成',
  'openapi_generated': 'OpenAPI 生成完成',
  'openapi_skipped': '跳过 OpenAPI 生成',
  'db_schema_generated': '数据库结构生成完成',
  'db_schema_skipped': '跳过数据库结构生成',
  'integrity_validated': '完整性校验通过',
  'cross_validation': '跨文件一致性校验',
  'cross_validation_skipped': '跳过跨文件校验',
  'api_consistency_issue': '发现 API 一致性问题',
  'api_contract_check': '检查 API 一致性',
  'final_validation': '最终项目验证',
  'validation_cache_hit': '校验缓存命中',
  'cache_hit': '缓存命中',
  'cache_loaded': '缓存已加载',
  'architect_cache_hit': '架构缓存命中',
  'incremental_loaded': '增量上下文已加载',
  'incremental_plan': '增量计划',
  'applying_patch': '应用补丁',
  'patch_applied': '补丁已应用',
  'refactor_start': '开始重构',
  'refactor_file_generated': '重构文件生成完成',
  'refactor_complete': '重构完成',
  'pause_for_cost_approval': '等待成本确认',
  'user_decision_timeout': '决策等待超时',
  'testing': '运行测试',
  'react_fallback': '启用增强生成模式',
  'pause_for_approval': '等待人工确认',
  'file_rejected': '文件已被拒绝',
  'validating_file': '验证文件内容',
  'reviewing_file': '审查代码质量',
  'layer_completed': '分层生成完成',
  'test_execution': '运行自动化测试',
  'test_passed': '测试全部通过',
  'test_failed': '测试存在失败',
  'auto_repair': '自动修复测试问题',
  'repair_completed': '修复完成',
  'saving_memory': '保存项目经验',
  'generation_complete': '项目生成完成',
  'incremental_analysis': '分析变更内容',
  'incremental_no_changes': '无变更，跳过生成',
  'tests_passed': '测试全部通过',
  'tests_failed_recovering': '测试失败，正在自动修复',
  'recovery_success': '自动修复成功',
  'recovery_failed': '自动修复失败',
  'requirement_association': '需求联想增强',
  'cross_file_validation': '跨文件一致性检查',
  'cross_file_fix': '自动修复一致性问题',
  'architecture_review': '架构设计审查',
  'cost_tracking': '成本追踪',
  'token_usage': 'Token 用量统计',
  'react_tool_call': '搜索项目文件',
  'react_tool_result': '获取搜索结果',
  'react_generating': '基于上下文生成代码',
  'designing_analysis': '设计评估维度',
  'requirement_analysis': '需求深度分析',
  'deep_evaluation': '深度评估中',
  'detecting_domain': '识别需求领域',
  'searching_history': '搜索历史项目',
  'deep_association': '深度关联分析',
  'devil_review': '对立面审查',
  'building_result': '构建联想结果',
  'awaiting_user_decision': '等待用户确认',
  'running': '运行中',
  'coding': '编码',
  'stopping': '正在停止',
  'completed': '已完成',
  'files_generated': '文件已生成',
  'complete': '完成',
  'failed': '失败',
  'cancelled': '已停止',
  'disconnected': '连接已断开',
};

String _stageLabel(String? stage, {String? status}) {
  if (stage == null || stage.isEmpty) {
    return switch (status) {
      'running' => '运行中',
      'awaitingDecision' => '等待决策',
      'stopping' => '正在停止',
      'disconnected' => '连接已断开',
      'success' => '完成',
      'failed' => '失败',
      'cancelled' => '已停止',
      _ => '等待任务',
    };
  }
  return _stageLabels[stage] ?? stage;
}

Color _statusColor(BuildContext context, String status) {
  final scheme = Theme.of(context).colorScheme;
  return switch (status) {
    'running' || 'stopping' => Colors.orange,
    'awaitingDecision' => Colors.blue,
    'disconnected' || 'failed' => scheme.error,
    'success' => Colors.green,
    _ => scheme.primary,
  };
}

class _RunStatusStrip extends StatelessWidget {
  const _RunStatusStrip({required this.task, this.showFailure = true});

  final Task? task;
  // A rejected start already shows its full reason with a retry button in the
  // action area; repeating it here produced two identical red lines.
  final bool showFailure;

  @override
  Widget build(BuildContext context) {
    final status = task?.status ?? 'idle';
    final color = _statusColor(context, status);
    final runId = task?.sessionId ?? task?.taskId;
    final progress = ((task?.progress ?? 0) / 100).clamp(0.0, 1.0).toDouble();
    final rawReason =
        showFailure && const {'failed', 'disconnected'}.contains(status)
        ? task?.errorJson['error']
        : null;
    final reason = rawReason is String && rawReason.trim().isNotEmpty
        ? rawReason.trim()
        : null;
    return Container(
      key: const Key('agentRunStatus'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              _StatusPill(
                key: const Key('agentRunStatusChip'),
                label: _statusLabel(status),
                color: color,
              ),
              const SizedBox(width: 8),
              const Text('阶段', style: TextStyle(fontSize: 12)),
              const SizedBox(width: 4),
              Flexible(
                child: _StatusPill(
                  key: const Key('agentRunStageChip'),
                  label: _stageLabel(task?.stage, status: task?.status),
                  color: color,
                ),
              ),
              const SizedBox(width: 8),
              Text('${task?.progress ?? 0}%'),
            ],
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              const Text('运行 ID', style: TextStyle(fontSize: 12)),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  runId ?? '尚未分配',
                  key: const Key('agentRunId'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          LinearProgressIndicator(value: progress),
          if (reason != null && status == 'disconnected') ...[
            const SizedBox(height: 8),
            Text(reason, style: TextStyle(color: color, fontSize: 12)),
          ],
        ],
      ),
    );
  }
}

class _StatusPill extends StatelessWidget {
  const _StatusPill({super.key, required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.16),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(color: color, fontWeight: FontWeight.w600),
      ),
    );
  }
}

class _OverviewCard extends StatelessWidget {
  const _OverviewCard({
    super.key,
    required this.workbench,
    required this.task,
    required this.scrollable,
  });

  final WorkbenchState workbench;
  final Task? task;
  final bool scrollable;

  @override
  Widget build(BuildContext context) {
    final progress = ((task?.progress ?? 0) / 100).clamp(0.0, 1.0).toDouble();
    final status = task?.status ?? workbench.agent?.status ?? 'idle';
    final statusColor = _statusColor(context, status);
    // The server sends the failure reason in the error payload. Disconnects
    // show theirs in the run strip above; failures stay in the overview.
    final rawFailure = status == 'failed' ? task?.errorJson['error'] : null;
    final failure = rawFailure is String && rawFailure.trim().isNotEmpty
        ? rawFailure.trim()
        : null;
    final content = Padding(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('任务概览', style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 18),
          _InfoRow(
            label: '会话',
            value: workbench.session?.id ?? task?.sessionId ?? '未绑定',
          ),
          _InfoRow(label: '任务', value: task?.taskId ?? '无'),
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Row(
              children: [
                SizedBox(
                  width: 48,
                  child: Text(
                    '阶段',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
                Expanded(
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: _StatusPill(
                      key: const Key('agentOverviewStageChip'),
                      label: _stageLabel(task?.stage, status: task?.status),
                      color: statusColor,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 18),
          Row(
            children: [
              Text('状态', style: Theme.of(context).textTheme.bodySmall),
              const Spacer(),
              Flexible(
                child: Align(
                  alignment: Alignment.centerRight,
                  child: _StatusPill(
                    key: const Key('agentOverviewStatusChip'),
                    label: _statusLabel(status),
                    color: statusColor,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text('进度', style: Theme.of(context).textTheme.bodySmall),
              Text('${task?.progress ?? 0}%'),
            ],
          ),
          const SizedBox(height: 8),
          LinearProgressIndicator(value: progress, minHeight: 8),
          if (failure != null) ...[
            const SizedBox(height: 18),
            Text('失败原因', style: Theme.of(context).textTheme.bodySmall),
            const SizedBox(height: 6),
            ModelServiceHint(error: failure),
          ],
        ],
      ),
    );
    return Card(
      key: const Key('agentOverviewCard'),
      child: scrollable
          ? SingleChildScrollView(
              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
              child: content,
            )
          : content,
    );
  }
}

class _InfoRow extends StatelessWidget {
  const _InfoRow({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 48,
            child: Text(label, style: Theme.of(context).textTheme.bodySmall),
          ),
          Expanded(
            child: Text(value, maxLines: 2, overflow: TextOverflow.ellipsis),
          ),
        ],
      ),
    );
  }
}

class _EventsCard extends StatefulWidget {
  const _EventsCard({
    required this.events,
    required this.task,
    this.startFailed = false,
  });

  final List<SseEvent> events;
  final Task? task;
  // True when the request was rejected before a server session existed. The
  // error card above offers a retry, so this area must not keep saying it is
  // waiting for output that will never arrive.
  final bool startFailed;

  @override
  State<_EventsCard> createState() => _EventsCardState();
}

class _EventsCardState extends State<_EventsCard> {
  final _scrollController = ScrollController();

  @override
  void didUpdateWidget(covariant _EventsCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.events.length != oldWidget.events.length) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!_scrollController.hasClients) return;
        _scrollController.jumpTo(_scrollController.position.maxScrollExtent);
      });
    }
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final active =
        widget.task != null &&
        const {
          'running',
          'awaitingDecision',
          'stopping',
          'disconnected',
        }.contains(widget.task!.status);
    final finalFiles = _finalFilesFrom(widget.events);
    final highlights = _eventHighlights(widget.events, finalFiles: finalFiles);
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Text(
                  '实时输出',
                  key: const Key('agentOutputStream'),
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const Spacer(),
                Text(
                  '${widget.events.length} 条',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ),
            if (highlights.isNotEmpty) ...[
              const SizedBox(height: 8),
              Container(
                key: const Key('agentEventHighlights'),
                width: double.infinity,
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.primary
                      .withValues(alpha: 0.06),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final line in highlights)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 2),
                        child: Text(
                          line,
                          style: const TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 12,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 12),
            Expanded(
              child: widget.events.isEmpty
                  ? Center(
                      child: Text(
                        widget.startFailed
                            ? '任务未能启动，请查看上方错误后重试。'
                            : active
                            ? '已提交，等待服务端流式输出…'
                            : '尚未开始运行',
                        style: Theme.of(context).textTheme.bodyMedium,
                      ),
                    )
                  : ListView.separated(
                      controller: _scrollController,
                      keyboardDismissBehavior:
                          ScrollViewKeyboardDismissBehavior.onDrag,
                      itemCount: widget.events.length,
                      separatorBuilder: (_, __) => const Divider(height: 16),
                      itemBuilder: (context, index) {
                        final event = widget.events[index];
                        final message = event.data?['message'];
                        if (event.type == 'thinking' &&
                            message is String &&
                            _hasToolCallFragment(message)) {
                          return _ToolCallThinkingTile(
                            detail: _toolCallDetail(message),
                          );
                        }
                        return SelectableText(
                          _eventLabel(event, finalFiles: finalFiles),
                          style: const TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 12,
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Collapsed card for a thinking event that carried raw tool-call JSON. The
/// body shows a Chinese-labelled summary so `tool`/`params` field names and
/// paired quotes never reach the run details.
class _ToolCallThinkingTile extends StatelessWidget {
  const _ToolCallThinkingTile({required this.detail});
  final String detail;

  @override
  Widget build(BuildContext context) {
    return ExpansionTile(
      key: const Key('agentToolCallDetail'),
      tilePadding: EdgeInsets.zero,
      childrenPadding: const EdgeInsets.only(bottom: 8),
      title: const Text(
        '思考 · 工具调用详情',
        style: TextStyle(fontFamily: 'monospace', fontSize: 12),
      ),
      children: [
        Align(
          alignment: Alignment.centerLeft,
          child: SelectableText(
            detail,
            style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
          ),
        ),
      ],
    );
  }
}
