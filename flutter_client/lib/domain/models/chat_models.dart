class ChatStreamEvent {
  const ChatStreamEvent({
    this.text = '',
    this.reasoningDelta = '',
    this.conversationId,
    this.model = '',
    this.error,
    this.errorCode,
    this.retryable = false,
    this.stage,
    this.stageStatus,
    this.sources = const [],
  });

  final String text;
  // 深度推理的思考增量。与正文分开累积，便于在气泡里单独折叠展示。
  final String reasoningDelta;
  final int? conversationId;
  // answering 阶段帧携带本轮实际使用的模型（自动选择时由服务端给出）。
  final String model;
  final String? error;
  final String? errorCode;
  final bool retryable;
  final String? stage;
  // 阶段帧的 status（started/skipped/completed/failed）。skipped 的搜索帧
  // 仅表示本轮不检索，不能据此显示「正在联网搜索」。
  final String? stageStatus;
  // 联网检索/附件解析产生的参考来源，随 stage 事件下发。
  final List<ChatSource> sources;
}

class ChatSource {
  const ChatSource({
    required this.kind,
    required this.title,
    this.url,
    this.snippet,
  });

  // "file" 表示附件，"web" 表示网页来源。
  final String kind;
  final String title;
  final String? url;
  final String? snippet;

  bool get isFile => kind == 'file';

  factory ChatSource.fromJson(Map<String, dynamic> json) {
    final url = json['url']?.toString().trim();
    final snippet = json['snippet']?.toString().trim();
    return ChatSource(
      kind: (json['kind'] ?? (url == null ? 'file' : 'web')).toString(),
      title: (json['title'] ?? url ?? '').toString(),
      url: url == null || url.isEmpty ? null : url,
      snippet: snippet == null || snippet.isEmpty ? null : snippet,
    );
  }
}

class ChatReply {
  const ChatReply({
    required this.text,
    this.conversationId,
    this.error,
    this.reasoning = '',
    this.sources = const [],
    this.model = '',
  });

  final String text;
  final int? conversationId;
  final String? error;
  final String reasoning;
  final List<ChatSource> sources;
  final String model;

  factory ChatReply.fromJson(Map<String, dynamic> json) {
    return ChatReply(
      text: (json['response'] ?? '').toString(),
      conversationId: json['conversation_id'] as int?,
      // The backend answers with HTTP 200 plus an `error` when it produced no
      // reply (e.g. an empty model response); dropping it would leave the user
      // with a blank assistant bubble and no explanation.
      error: json['error'] == null ? null : '${json['error']}',
      reasoning: (json['thinking'] ?? '').toString(),
      sources: _sourcesFrom(json['sources']),
      model: (json['model'] ?? '').toString(),
    );
  }

  static List<ChatSource> _sourcesFrom(Object? raw) {
    if (raw is! List) return const [];
    return [
      for (final item in raw)
        if (item is Map) ChatSource.fromJson(Map<String, dynamic>.from(item)),
    ];
  }
}

/// Upload state of the attachments carried by one user turn. A turn that is
/// cancelled while its file body is still in flight keeps the chip visible but
/// must not look like a successful send.
enum ChatAttachmentStatus { sent, uploading, cancelled }

class ChatMessage {
  const ChatMessage({
    required this.text,
    required this.fromUser,
    this.attachments = const [],
    this.sources = const [],
    this.reasoning = '',
    this.model = '',
    this.attachmentStatus = ChatAttachmentStatus.sent,
  });
  final String text;
  final bool fromUser;
  // Attachment display names carried by a user turn so the composer card can
  // move into the message bubble once the turn is sent (A131).
  final List<String> attachments;
  // 联网检索/附件解析的参考来源，仅助手消息携带。
  final List<ChatSource> sources;
  // 深度推理的思考过程，与正文分离以便单独折叠。
  final String reasoning;
  // 产生这条回复的模型标识。历史记录从 metadata.model 恢复，实时回复
  // 使用本轮选择的模型；为空表示由服务端自动选择。
  final String model;
  // 仅用户消息有意义：附件是否已上传完成，或在上传中被取消。
  final ChatAttachmentStatus attachmentStatus;
}

class ChatHistoryItem {
  const ChatHistoryItem({
    required this.id,
    required this.title,
    this.prompt = '',
    this.createdAt,
    this.messageCount = 0,
  });

  final int id;
  final String title;
  final String prompt;
  final String? createdAt;
  final int messageCount;

  ChatHistoryItem copyWith({String? title, String? prompt, int? messageCount}) {
    return ChatHistoryItem(
      id: id,
      title: title ?? this.title,
      prompt: prompt ?? this.prompt,
      createdAt: createdAt,
      messageCount: messageCount ?? this.messageCount,
    );
  }

  factory ChatHistoryItem.fromJson(Map<String, dynamic> json) {
    final raw = json['conversation_id'] ?? json['id'];
    final id = raw is num ? raw.toInt() : int.tryParse('$raw');
    if (id == null) {
      throw const FormatException('历史会话缺少有效的 conversation_id');
    }
    final prompt = (json['prompt'] ?? '').toString();
    final title = (json['title'] ?? '').toString().trim();
    final rawCount = json['message_count'];
    final messageCount = rawCount is num
        ? rawCount.toInt()
        : int.tryParse('${rawCount ?? ''}') ?? 0;
    return ChatHistoryItem(
      id: id,
      title: title.isNotEmpty ? title : (prompt.isEmpty ? '历史会话' : prompt),
      prompt: prompt,
      createdAt: json['created_at']?.toString(),
      messageCount: messageCount,
    );
  }
}
