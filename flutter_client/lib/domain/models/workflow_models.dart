import '../../utils/server_time.dart';

class WorkflowNode {
  const WorkflowNode({
    required this.id,
    required this.type,
    this.dependencies = const [],
    this.params = const {},
    this.status = 'pending',
    this.result,
    this.error,
  });
  factory WorkflowNode.fromJson(Map<String, dynamic> json) => WorkflowNode(
    id: json['id'] as String,
    type: json['type'] as String,
    dependencies: List<String>.from(json['depends_on'] as List? ?? []),
    params: Map<String, dynamic>.from(json['params'] as Map? ?? {}),
    status: json['status'] as String? ?? 'pending',
    result: json['result'],
    error: json['error'] as String?,
  );
  final String id, type, status;
  final List<String> dependencies;
  final Map<String, dynamic> params;
  final Object? result;
  final String? error;

  /// A node is terminal once it can no longer transition. Used to decide which
  /// nodes must be marked cancelled when the local subscription is dropped.
  bool get terminal =>
      ['completed', 'failed', 'skipped', 'cancelled'].contains(status);

  WorkflowNode copyWith({String? status}) => WorkflowNode(
    id: id,
    type: type,
    dependencies: dependencies,
    params: params,
    status: status ?? this.status,
    result: result,
    error: error,
  );

  WorkflowNode update(Map<String, dynamic> event) => WorkflowNode(
    id: id,
    type: type,
    dependencies: dependencies,
    params: params,
    status: event['event'] == 'node_started'
        ? 'running'
        : event['success'] == true
        ? 'completed'
        : 'failed',
    result: event['data'],
    error: event['error'] as String?,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'type': type,
    'depends_on': dependencies,
    'params': params,
    'status': status,
    'result': result,
    'error': error,
  };
}

class WorkflowSnapshot {
  const WorkflowSnapshot({
    this.id,
    this.status = 'idle',
    this.nodes = const [],
    this.summary,
  });
  factory WorkflowSnapshot.fromJson(Map<String, dynamic> json) =>
      WorkflowSnapshot(
        id: json['workflow_id'] as String,
        status: json['status'] as String,
        nodes: ((json['task_graph'] as Map?)?['nodes'] as List? ?? [])
            .map(
              (e) => WorkflowNode.fromJson(Map<String, dynamic>.from(e as Map)),
            )
            .toList(),
        summary: json['summary'],
      );
  final String? id;
  final String status;
  final List<WorkflowNode> nodes;
  final Object? summary;
  bool get terminal => [
    'completed',
    'failed',
    'cancelled',
    'partial_success',
    'timeout',
  ].contains(status);

  Map<String, dynamic> toJson() => {
    'workflow_id': id,
    'status': status,
    'task_graph': {'nodes': [for (final node in nodes) node.toJson()]},
    'summary': summary,
  };
}

const workflowEventLabels = <String, String>{
  'workflow_started': '工作流已启动',
  'continuation_context': '继续之前的工作流',
  'task_graph_generated': '任务图已生成',
  'node_started': '节点开始执行',
  'node_completed': '节点执行完成',
  'node_skipped': '节点已跳过',
  'node_failed': '节点执行失败',
  'node_fallback': '已自动切换执行方式',
  'heartbeat': '心跳',
  'workflow_paused': '工作流已暂停',
  'workflow_resumed': '工作流已恢复',
  'workflow_completed': '工作流已完成',
  'workflow_error': '工作流执行失败',
  'workflow_cancelled': '工作流已取消',
  'workflow_exported': '工作流已导出',
};

const workflowStatusLabels = <String, String>{
  'idle': '未开始',
  'pending': '等待中',
  'queued': '排队中',
  'connecting': '连接中',
  'decomposing': '正在拆解任务',
  'running': '执行中',
  'completed': '已完成',
  'success': '成功',
  'failed': '失败',
  'cancelled': '已取消',
  'partial_success': '部分成功',
  'timeout': '超时',
  'disconnected': '已断开',
  'paused': '已暂停',
  'skipped': '已跳过',
  'waiting_approval': '待确认',
  'created': '已创建',
  'deleted': '已删除',
  'imported': '已导入',
  'unknown': '未知',
};

String workflowStatusLabel(String? status) {
  final value = status?.trim() ?? '';
  return workflowStatusLabels[value] ?? '未知';
}

class WorkflowEvent {
  WorkflowEvent({
    required this.type,
    required this.timestamp,
    required Map<String, dynamic> payload,
  }) : payload = Map.unmodifiable(payload);

  factory WorkflowEvent.fromJson(Map<String, dynamic> json) => WorkflowEvent(
    type: (json['event'] ?? json['type'] ?? 'unknown').toString(),
    timestamp:
        parseServerTime(json['timestamp']) ??
        DateTime.now(),
    payload: json,
  );

  final String type;
  final DateTime timestamp;
  final Map<String, dynamic> payload;

  String get label => workflowEventLabels[type] ?? '未知事件（$type）';

  String get timeLabel {
    final time = timestamp.toLocal();
    final now = DateTime.now();
    final clock =
        '${time.hour.toString().padLeft(2, '0')}:'
        '${time.minute.toString().padLeft(2, '0')}:'
        '${time.second.toString().padLeft(2, '0')}';
    final sameDay =
        time.year == now.year && time.month == now.month && time.day == now.day;
    return sameDay ? clock : '${time.month}/${time.day} $clock';
  }

  Map<String, dynamic> toJson() => {
    ...payload,
    'event': type,
    'timestamp': timestamp.toUtc().toIso8601String(),
  };
}
