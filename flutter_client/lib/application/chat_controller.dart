import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'auth_controller.dart';
import 'provider_key_controller.dart';
import '../infrastructure/auth/cloud_auth_client.dart';
import '../infrastructure/chat/chat_client.dart';
import '../domain/models/chat_models.dart';

const _unset = Object();

class ChatState {
  const ChatState({
    this.messages = const [],
    this.loading = false,
    this.loadingConversation = false,
    this.error,
    this.errorCode,
    this.retryable = false,
    this.conversationId,
    this.history = const [],
    this.uploading = false,
    this.uploadProgress,
    this.cancelled = false,
    this.cancelledWithContent = false,
    this.cancelledDuringUpload = false,
    this.stage,
  });
  final List<ChatMessage> messages;
  final bool loading;
  final bool loadingConversation;
  final String? error;
  final String? errorCode;
  final bool retryable;
  final int? conversationId;
  final List<ChatHistoryItem> history;
  final bool uploading;

  /// 0..1 while a file body is being sent, null when the size is unknown.
  final double? uploadProgress;
  final bool cancelled;

  /// Whether a cancel happened after at least some answer text had arrived.
  /// The notice reads differently when nothing was received.
  final bool cancelledWithContent;

  /// A cancel that happened while an attachment body was still uploading. The
  /// turn has no reply yet, so the notice must talk about the attachment
  /// instead of "received content".
  final bool cancelledDuringUpload;
  final String? stage;

  ChatState copyWith({
    List<ChatMessage>? messages,
    bool? loading,
    bool? loadingConversation,
    String? error,
    String? errorCode,
    bool? retryable,
    int? conversationId,
    List<ChatHistoryItem>? history,
    bool? uploading,
    Object? uploadProgress = _unset,
    bool? cancelled,
    bool? cancelledWithContent,
    bool? cancelledDuringUpload,
    Object? stage = _unset,
  }) {
    return ChatState(
      messages: messages ?? this.messages,
      loading: loading ?? this.loading,
      loadingConversation: loadingConversation ?? this.loadingConversation,
      error: error,
      errorCode: errorCode,
      retryable: retryable ?? false,
      conversationId: conversationId ?? this.conversationId,
      history: history ?? this.history,
      uploading: uploading ?? this.uploading,
      uploadProgress: identical(uploadProgress, _unset)
          ? this.uploadProgress
          : uploadProgress as double?,
      cancelled: cancelled ?? this.cancelled,
      cancelledWithContent: cancelledWithContent ?? this.cancelledWithContent,
      cancelledDuringUpload:
          cancelledDuringUpload ?? this.cancelledDuringUpload,
      stage: identical(stage, _unset) ? this.stage : stage as String?,
    );
  }
}

class ChatController extends Notifier<ChatState> {
  StreamSubscription<ChatStreamEvent>? _subscription;
  Timer? _streamIdleTimer;
  // 「已取消，已接收的内容已保留」是一次性提示，取消后自动收起，
  // 避免一直挂在输入区上方直到下一次发送。
  Timer? _cancelNoticeTimer;
  Completer<void>? _completion;
  int _operation = 0;

  @override
  ChatState build() {
    // A refresh rotates the access-token reference while keeping the same
    // account. Watching the reference treated that as an account switch and
    // wiped the active conversation, so the next turn silently started a new
    // server-side conversation.
    ref.watch(authControllerProvider.select((auth) => auth.session?.username));
    ref.onDispose(_invalidate);
    return const ChatState();
  }

  void _invalidate() {
    _operation++;
    _streamIdleTimer?.cancel();
    _streamIdleTimer = null;
    _cancelNoticeTimer?.cancel();
    _cancelNoticeTimer = null;
    unawaited(_ignoreCancel(_subscription));
    _subscription = null;
    final completion = _completion;
    if (completion != null && !completion.isCompleted) completion.complete();
    _completion = null;
  }

  static Future<void> _ignoreCancel(
    StreamSubscription<ChatStreamEvent>? subscription,
  ) async {
    try {
      await subscription?.cancel();
    } catch (_) {
      // A broken stream can fail to cancel; the caller has already moved on.
    }
  }

  void cancel() {
    _invalidate();
    final uploadingAttachments = state.uploading;
    final hasContent = state.messages.any(
      (message) =>
          !message.fromUser &&
          (message.text.trim().isNotEmpty ||
              message.reasoning.trim().isNotEmpty),
    );
    // Mark the optimistic user bubble so the chip does not look like it was
    // sent successfully when the upload was interrupted.
    final messages = uploadingAttachments
        ? [
            for (final message in state.messages)
              if (message.fromUser &&
                  message.attachments.isNotEmpty &&
                  message.attachmentStatus == ChatAttachmentStatus.uploading)
                ChatMessage(
                  text: message.text,
                  fromUser: true,
                  attachments: message.attachments,
                  attachmentStatus: ChatAttachmentStatus.cancelled,
                )
              else
                message,
          ]
        : state.messages;
    state = state.copyWith(
      messages: messages,
      loading: false,
      loadingConversation: false,
      uploading: false,
      cancelled: true,
      cancelledWithContent: hasContent,
      cancelledDuringUpload: uploadingAttachments,
      stage: null,
    );
    _cancelNoticeTimer?.cancel();
    _cancelNoticeTimer = Timer(const Duration(seconds: 4), () {
      _cancelNoticeTimer = null;
      if (!state.cancelled) return;
      state = state.copyWith(
        cancelled: false,
        cancelledWithContent: false,
        cancelledDuringUpload: false,
      );
    });
  }

  void reset() {
    _invalidate();
    state = const ChatState();
  }

  /// Removes every message from [keep] onward while preserving the conversation
  /// id. Used by "重新生成" so the prompt stays visible and only the answer (and
  /// anything after it) is replaced.
  void truncateMessages(int keep) {
    final messages = state.messages;
    final bounded = keep.clamp(0, messages.length);
    if (bounded >= messages.length) return;
    state = state.copyWith(
      messages: messages.sublist(0, bounded),
      error: null,
      errorCode: null,
      retryable: false,
      stage: null,
    );
  }

  /// Refreshes the cached history list. Returns the failure text for the
  /// caller to render, or null when the refresh succeeded (or was discarded
  /// because the account changed). History errors stay inside the history
  /// sheet instead of replacing the chat-level error banner.
  Future<String?> loadHistory() async {
    final operation = _operation;
    final username = ref.read(authControllerProvider).session?.username;
    try {
      final items = await ChatClient(ref.read(authenticatedClientProvider))
          .history();
      if (operation != _operation ||
          username != ref.read(authControllerProvider).session?.username) {
        return null;
      }
      state = state.copyWith(history: items);
      return null;
    } catch (error) {
      if (operation != _operation ||
          username != ref.read(authControllerProvider).session?.username) {
        return null;
      }
      return error.toString();
    }
  }

  /// Drops a conversation from the cached list after it was deleted, so
  /// reopening the history sheet cannot briefly show the stale row again.
  void removeHistory(int conversationId) {
    final remaining = state.history
        .where((item) => item.id != conversationId)
        .toList();
    if (remaining.length == state.history.length) return;
    state = state.copyWith(history: remaining);
  }

  /// Applies a successful rename locally so the sheet shows the new title
  /// immediately instead of waiting for the next list fetch.
  void renameHistory(int conversationId, String title) {
    final current = state.history;
    if (!current.any((item) => item.id == conversationId)) return;
    if (current.any(
      (item) => item.id == conversationId && item.title == title,
    )) {
      return;
    }
    state = state.copyWith(
      history: [
        for (final item in current)
          if (item.id == conversationId) item.copyWith(title: title) else item,
      ],
    );
  }

  Future<void> loadConversation(ChatHistoryItem item) async {
    _invalidate();
    final operation = _operation;
    state = state.copyWith(
      loading: true,
      loadingConversation: true,
      uploading: false,
      cancelled: false,
      stage: null,
    );
    try {
      final messages = await ChatClient(ref.read(authenticatedClientProvider))
          .detail(item.id);
      if (operation != _operation) return;
      state = state.copyWith(
        loading: false,
        loadingConversation: false,
        messages: messages,
        conversationId: item.id,
        error: null,
        stage: null,
      );
    } catch (error) {
      if (operation != _operation) return;
      state = state.copyWith(
        loading: false,
        loadingConversation: false,
        error: error.toString(),
        stage: null,
      );
    }
  }

  Future<void> send(
    String prompt, {
    String? model,
    String? apiKeyToken,
    bool reasoning = false,
    bool? search,
    List<Map<String, dynamic>>? files,
    List<String> filePaths = const [],
    List<String> fileNames = const [],
    bool streaming = false,
    bool appendUser = true,
  }) async {
    final value = prompt.trim();
    if (value.isEmpty || state.loading) return;
    _cancelNoticeTimer?.cancel();
    _cancelNoticeTimer = null;
    final operation = ++_operation;
    final completion = Completer<void>();
    _completion = completion;
    // Prefer the picker's original filename for display; fall back to the path
    // basename for callers that only pass filePaths.
    final attachmentNames = fileNames.isNotEmpty
        ? fileNames
        : filePaths.map((path) => path.split(RegExp(r'[/\\]')).last).toList();
    final priorMessages = state.messages;
    final messages = [
      ...priorMessages,
      if (appendUser)
        ChatMessage(
          text: value,
          fromUser: true,
          attachments: attachmentNames,
          attachmentStatus: attachmentNames.isEmpty
              ? ChatAttachmentStatus.sent
              : ChatAttachmentStatus.uploading,
        ),
    ];
    final conversationId = state.conversationId;
    state = state.copyWith(
      messages: messages,
      loading: true,
      loadingConversation: false,
      error: null,
      cancelled: false,
      uploading: filePaths.isNotEmpty,
      uploadProgress: filePaths.isEmpty ? null : 0.0,
      stage: null,
    );
    // Resolve the provider key after the user bubble is visible. On a slow
    // network this used to be awaited before `send`, leaving the turn looking
    // unsent for 15-20 seconds with only the pending indicator.
    var resolvedKeyToken = apiKeyToken;
    if (resolvedKeyToken == null) {
      var keyState = ref.read(providerKeyControllerProvider);
      if (keyState.selected == null && keyState.items.isEmpty) {
        await ref.read(providerKeyControllerProvider.notifier).load();
        if (operation != _operation) return;
        keyState = ref.read(providerKeyControllerProvider);
      }
      resolvedKeyToken = keyState.selected?.token;
      for (final item in keyState.items) {
        resolvedKeyToken ??= item.isUsable ? item.token : null;
      }
    }
    var turnAccepted = false;
    try {
      final api = ref.read(authenticatedClientProvider);
      final attachments = [...?files];
      for (final path in filePaths) {
        state = state.copyWith(uploading: true, uploadProgress: 0.0);
        final uploaded = await Future.any<Map<String, dynamic>?>([
          api.uploadFile(
            path,
            onProgress: (sent, total) {
              if (operation != _operation || total <= 0) return;
              state = state.copyWith(
                uploadProgress: (sent / total).clamp(0.0, 1.0),
              );
            },
          ),
          completion.future.then((_) => null),
        ]);
        if (operation != _operation || uploaded == null) return;
        // `server_path` is the unique stored path. Falling back to the bare
        // filename made two different files with the same name collapse into
        // one attachment on the server.
        final serverPath = uploaded['server_path'] ?? uploaded['filename'];
        if (serverPath is! String || serverPath.trim().isEmpty) {
          throw const FormatException('上传响应缺少文件名，无法发送附件');
        }
        final name = uploaded['name'] ?? uploaded['filename'];
        attachments.add({
          'server_path': serverPath,
          'name': name is String && name.trim().isNotEmpty
              ? name
              : path.split(RegExp(r'[/\\]')).last,
          'type':
              uploaded['type'] ??
              uploaded['content_type'] ??
              'application/octet-stream',
        });
      }
      if (operation != _operation) return;
      turnAccepted = true;
      state = state.copyWith(
        uploading: false,
        uploadProgress: null,
        messages: [
          for (final message in state.messages)
            if (message.fromUser &&
                message.attachmentStatus == ChatAttachmentStatus.uploading)
              ChatMessage(
                text: message.text,
                fromUser: true,
                attachments: message.attachments,
                attachmentStatus: ChatAttachmentStatus.sent,
              )
            else
              message,
        ],
      );
      final client = ChatClient(api);
      if (streaming) {
        var text = '';
        var reasoningText = '';
        // Prefer the model reported by the answering stage: when the user
        // leaves the picker on "auto" the request carries no model key and only
        // the server knows which one actually ran.
        var replyModel = model ?? '';
        var sources = <ChatSource>[];
        void armIdleTimer() {
          _streamIdleTimer?.cancel();
          // 所有模式统一 60 秒空闲阈值。推理模式此前放宽到 180 秒，断网时
          // 会出现长时间停在“正在生成回复…”且没有任何提示。
          _streamIdleTimer = Timer(const Duration(seconds: 60), () {
            if (operation != _operation || completion.isCompleted) return;
            _streamIdleTimer = null;
            final stalled = _subscription;
            _subscription = null;
            _completion = null;
            unawaited(_ignoreCancel(stalled));
            state = state.copyWith(
              loading: false,
              loadingConversation: false,
              error: '等待回复超时，请稍后重试',
              errorCode: 'stream_timeout',
              retryable: true,
              stage: null,
            );
            completion.complete();
          });
        }

        _subscription = client
            .streamEvents(
              prompt: value,
              conversationId: conversationId,
              model: model,
              apiKeyToken: resolvedKeyToken,
              reasoning: reasoning,
              search: search,
              files: attachments.isEmpty ? null : attachments,
            )
            .listen(
              (event) {
                // Stage/heartbeat frames carry no payload; resetting for them
                // lets a stalled turn wait forever. Reasoning and source
                // frames are real progress, so they do keep the stream alive.
                if (event.text.trim().isNotEmpty ||
                    event.reasoningDelta.trim().isNotEmpty ||
                    event.sources.isNotEmpty) {
                  armIdleTimer();
                }
                if (operation != _operation || completion.isCompleted) return;
                text += event.text;
                reasoningText += event.reasoningDelta;
                if (event.model.isNotEmpty) replyModel = event.model;
                if (event.sources.isNotEmpty) sources = event.sources;
                final skippedSearch =
                    event.stage == 'searching' &&
                    event.stageStatus == 'skipped';
                final nextStage = event.text.isNotEmpty || skippedSearch
                    ? null
                    : event.stage ?? state.stage;
                state = state.copyWith(
                  conversationId: event.conversationId,
                  stage: nextStage,
                  messages: [
                    ...messages,
                    if (text.trim().isNotEmpty ||
                        reasoningText.trim().isNotEmpty ||
                        sources.isNotEmpty)
                      ChatMessage(
                        text: text,
                        fromUser: false,
                        reasoning: reasoningText,
                        sources: sources,
                        model: replyModel,
                      ),
                  ],
                  error: event.error,
                  errorCode: event.errorCode,
                  retryable: event.retryable,
                );
                if (event.error != null) {
                  completion.complete();
                  unawaited(_ignoreCancel(_subscription));
                }
              },
              onError: (Object error, StackTrace stack) {
                _streamIdleTimer?.cancel();
                _streamIdleTimer = null;
                if (!completion.isCompleted) {
                  completion.completeError(error, stack);
                }
              },
              onDone: () {
                _streamIdleTimer?.cancel();
                _streamIdleTimer = null;
                if (!completion.isCompleted &&
                    operation == _operation &&
                    text.trim().isEmpty &&
                    state.error == null) {
                  state = state.copyWith(
                    error: '未获取到回复，点击重试',
                    errorCode: 'empty_response',
                    retryable: true,
                    stage: null,
                  );
                }
                if (!completion.isCompleted) completion.complete();
              },
              cancelOnError: true,
            );
        armIdleTimer();
        await completion.future;
        _streamIdleTimer?.cancel();
        _streamIdleTimer = null;
        if (operation != _operation) return;
        _subscription = null;
        _completion = null;
        state = state.copyWith(
          loading: false,
          loadingConversation: false,
          error: state.error,
          errorCode: state.errorCode,
          retryable: state.retryable,
          stage: null,
        );
        return;
      }
      final reply = await Future.any<ChatReply?>([
        client.send(
          prompt: value,
          conversationId: conversationId,
          model: model,
          apiKeyToken: resolvedKeyToken,
          reasoning: reasoning,
          search: search,
          files: attachments.isEmpty ? null : attachments,
        ),
        completion.future.then((_) => null),
      ]);
      if (operation != _operation || reply == null) return;
      _completion = null;
      final text = reply.text.trim();
      state = state.copyWith(
        loading: false,
        loadingConversation: false,
        error: reply.error,
        errorCode: reply.error == null ? null : 'model_service_error',
        retryable: reply.error != null,
        messages: text.isEmpty
            ? messages
            : [
                ...messages,
                ChatMessage(
                  text: reply.text,
                  fromUser: false,
                  reasoning: reply.reasoning,
                  sources: reply.sources,
                  model: reply.model.isEmpty ? (model ?? '') : reply.model,
                ),
              ],
        conversationId: reply.conversationId ?? conversationId,
        stage: null,
      );
    } catch (error) {
      if (operation != _operation) return;
      _subscription = null;
      _completion = null;
      _streamIdleTimer?.cancel();
      _streamIdleTimer = null;
      final message = error is TimeoutException
          ? '等待回复超时，请稍后重试'
          : error.toString();
      final status = error is CloudAuthException ? error.statusCode : null;
      // A deterministic 4xx rejection (wrong type, too large, invalid params)
      // will fail the same way on retry; only transport/server failures are
      // recoverable. 408/429 are transient despite being 4xx.
      final rejected =
          !turnAccepted &&
          status != null &&
          status >= 400 &&
          status < 500 &&
          status != 408 &&
          status != 429;
      state = state.copyWith(
        loading: false,
        loadingConversation: false,
        uploading: false,
        uploadProgress: null,
        // The turn was never accepted, so its optimistic user bubble must not
        // remain: keeping it made a resend produce a duplicate message that no
        // longer carried the attachments.
        messages: turnAccepted || !appendUser ? state.messages : priorMessages,
        error: message,
        errorCode: turnAccepted
            ? 'stream_error'
            : rejected
            ? 'attachment_rejected'
            : 'attachment_upload_failed',
        retryable: !rejected,
        stage: null,
      );
    }
  }
}

final chatControllerProvider = NotifierProvider<ChatController, ChatState>(
  ChatController.new,
);
