import 'dart:async';

import '../auth/authenticated_client.dart';
import '../../domain/models/chat_models.dart';

import 'dart:convert';

/// Splits model output that merges reasoning into the answer body.
///
/// Some reasoning providers stream `` blocks (or the DeepSeek
/// `<|begin▁of▁thinking｜>` marker) inside the normal content delta instead of
/// the dedicated `reasoning_content` field. Left untouched the whole thinking
/// passage renders as the answer. This splitter reroutes the enclosed text to
/// the reasoning channel and keeps the answer bubble clean, buffering a short
/// tail so a tag split across two deltas is not leaked as text.
class _ThinkTagSplitter {
  static const _openTags = <String>[
    '<think>',
    '<thinking>',
    '<|begin▁of▁thinking｜>',
    '<｜begin▁of▁thinking｜>',
    '<|begin▁of▁thinking|>',
  ];
  static const _closeTags = <String>[
    '</think>',
    '</thinking>',
    '<｜end▁of▁thinking｜>',
    '<|end▁of▁thinking｜>',
    '<|end▁of▁thinking|>',
  ];

  final StringBuffer _buffer = StringBuffer();
  bool _inThinking = false;

  ({String text, String reasoning}) add(String chunk) {
    _buffer.write(chunk);
    final text = StringBuffer();
    final reasoning = StringBuffer();
    while (true) {
      final buffer = _buffer.toString();
      if (buffer.isEmpty) break;
      if (_inThinking) {
        final hit = _firstIndexOf(buffer, _closeTags);
        if (hit != null) {
          reasoning.write(buffer.substring(0, hit.index));
          final rest = buffer.substring(hit.index + hit.length);
          _buffer
            ..clear()
            ..write(rest);
          _inThinking = false;
          continue;
        }
        final keep = _partialSuffixLength(buffer, _closeTags);
        reasoning.write(buffer.substring(0, buffer.length - keep));
        _reset(buffer.substring(buffer.length - keep));
        break;
      }
      final hit = _firstIndexOf(buffer, _openTags);
      if (hit != null) {
        text.write(buffer.substring(0, hit.index));
        // An opening tag that is itself still incomplete (`<thi`) must wait for
        // the next delta rather than being flushed as answer text.
        final rest = buffer.substring(hit.index + hit.length);
        _buffer
          ..clear()
          ..write(rest);
        _inThinking = true;
        continue;
      }
      final keep = _partialSuffixLength(buffer, _openTags);
      text.write(buffer.substring(0, buffer.length - keep));
      _reset(buffer.substring(buffer.length - keep));
      break;
    }
    return (text: text.toString(), reasoning: reasoning.toString());
  }

  ({String text, String reasoning}) flush() {
    final buffer = _buffer.toString();
    _buffer.clear();
    return _inThinking
        ? (text: '', reasoning: buffer)
        : (text: buffer, reasoning: '');
  }

  void _reset(String value) {
    _buffer
      ..clear()
      ..write(value);
  }

  static ({int index, int length})? _firstIndexOf(
    String buffer,
    List<String> tags,
  ) {
    ({int index, int length})? best;
    for (final tag in tags) {
      final index = buffer.indexOf(tag);
      if (index < 0) continue;
      if (best == null || index < best.index) {
        best = (index: index, length: tag.length);
      }
    }
    return best;
  }

  /// Length of the buffer tail that could still become one of [tags] once more
  /// characters arrive; it must be held back instead of emitted.
  static int _partialSuffixLength(String buffer, List<String> tags) {
    var keep = 0;
    for (final tag in tags) {
      final max = tag.length < buffer.length ? tag.length : buffer.length;
      for (var len = max; len > keep; len--) {
        if (buffer.endsWith(tag.substring(0, len))) {
          keep = len;
          break;
        }
      }
    }
    return keep;
  }
}

class ChatClient {
  ChatClient(this.api);

  final AuthenticatedClient api;

  Future<ChatReply> send({
    required String prompt,
    int? conversationId,
    String? model,
    String? apiKeyToken,
    bool reasoning = false,
    bool? search,
    List<Map<String, dynamic>>? files,
  }) async {
    final result = await api.requestJson(
      '/api/v1/chat',
      method: 'POST',
      body: {
        'prompt': prompt,
        'stream': false,
        if (conversationId != null) 'conversation_id': conversationId,
        if (model != null) 'model': model,
        if (apiKeyToken != null) 'api_key_token': apiKeyToken,
        'use_reasoning': reasoning,
        // The toggle means "allow web search", so keep the decision automatic:
        // a forced `on` made simple arithmetic run a full retrieval round.
        if (search != null) 'search_mode': search ? 'auto' : 'off',
        if (files != null) 'files': files,
      },
    );
    return ChatReply.fromJson(Map<String, dynamic>.from(result as Map));
  }

  Stream<String> stream({
    required String prompt,
    int? conversationId,
    String? model,
    String? apiKeyToken,
    bool reasoning = false,
    bool? search,
    List<Map<String, dynamic>>? files,
  }) async* {
    await for (final event in streamEvents(
      prompt: prompt,
      conversationId: conversationId,
      model: model,
      apiKeyToken: apiKeyToken,
      reasoning: reasoning,
      search: search,
      files: files,
    )) {
      if (event.error != null) throw StateError(event.error!);
      if (event.text.isNotEmpty) yield event.text;
    }
  }

  Stream<ChatStreamEvent> streamEvents({
    required String prompt,
    int? conversationId,
    String? model,
    String? apiKeyToken,
    bool reasoning = false,
    bool? search,
    List<Map<String, dynamic>>? files,
  }) async* {
    final request = await api.sendJsonStream('/api/v1/chat', {
      'prompt': prompt,
      'stream': true,
      if (conversationId != null) 'conversation_id': conversationId,
      if (model != null) 'model': model,
      if (apiKeyToken != null) 'api_key_token': apiKeyToken,
      'use_reasoning': reasoning,
      // See send(): `on` maps to automatic judgement instead of a forced search.
      if (search != null) 'search_mode': search ? 'auto' : 'off',
      if (files != null) 'files': files,
    });
    yield* parseStream(request);
  }

  // The server can append JSON metadata directly after unframed plain text.
  static Stream<ChatStreamEvent> parseStream(Stream<List<int>> bytes) {
    var buffer = '';
    var skipNewline = false;
    var sawText = false;
    // Only content deltas that did not arrive as `reasoning_content` go through
    // the splitter; once a model emits inline reasoning markup every following
    // answer chunk must keep the same state.
    final thinkSplitter = _ThinkTagSplitter();
    // A transformer forwards cancellation even while the source is idle.
    return bytes
        .transform(utf8.decoder)
        .transform(
          StreamTransformer<String, ChatStreamEvent>.fromHandlers(
            handleData: (chunk, sink) {
              buffer += chunk;
              while (buffer.isNotEmpty) {
                if (skipNewline) {
                  if (buffer == '\r') break;
                  if (buffer.startsWith('\r\n')) {
                    buffer = buffer.substring(2);
                  } else if (buffer.startsWith('\n')) {
                    buffer = buffer.substring(1);
                  }
                  skipNewline = false;
                  if (buffer.isEmpty) break;
                }
                final start = buffer.indexOf('{');
                if (start != 0) {
                  final end = start < 0 ? buffer.length : start;
                  final text = buffer.substring(0, end);
                  if (text.isNotEmpty) sawText = true;
                  sink.add(ChatStreamEvent(text: text));
                  buffer = buffer.substring(end);
                  continue;
                }
                var depth = 0;
                var quoted = false;
                var escaped = false;
                var end = -1;
                for (var i = 0; i < buffer.length; i++) {
                  final char = buffer[i];
                  if (quoted) {
                    if (escaped) {
                      escaped = false;
                    } else if (char == '\\') {
                      escaped = true;
                    } else if (char == '"') {
                      quoted = false;
                    }
                  } else if (char == '"') {
                    quoted = true;
                  } else if (char == '{') {
                    depth++;
                  } else if (char == '}' && --depth == 0) {
                    end = i + 1;
                    break;
                  }
                }
                if (end < 0) break;
                final raw = buffer.substring(0, end);
                buffer = buffer.substring(end);
                Map<String, dynamic>? json;
                try {
                  json = jsonDecode(raw) as Map<String, dynamic>;
                } on FormatException {
                  // Braces in prose/code are preserved verbatim.
                }
                // Keys of the stream contract. `stage` marks the backend's
                // progress frames (`parsing`/`searching`/`answering`), which
                // carry no reply text: the web client renders them as stage
                // labels, so they must not fall through to the text branch.
                if (json == null ||
                    !json.keys.any(
                      (key) => const {
                        'conversation_id',
                        'delta',
                        'content',
                        'response',
                        'error',
                        'done',
                        'interrupted',
                        'choices',
                        'stage',
                        'sources',
                      }.contains(key),
                    )) {
                  sink.add(ChatStreamEvent(text: raw));
                  continue;
                }
                skipNewline = true;
                final id = int.tryParse('${json['conversation_id']}');
                final error = json['error'];
                final errorCode = json['code']?.toString();
                final choices = json['choices'];
                final choice =
                    choices is List &&
                        choices.isNotEmpty &&
                        choices.first is Map
                    ? choices.first as Map
                    : const {};
                final delta =
                    json['delta'] ??
                    json['content'] ??
                    json['response'] ??
                    choice['delta'];
                final reasoning =
                    delta is Map &&
                    (delta['reasoning_content'] != null ||
                        delta['reasoning'] != null);
                final stage = json['stage'] != null
                    ? json['stage'].toString()
                    : reasoning
                    ? 'reasoning'
                    : null;
                final stageStatus = json['status']?.toString();
                final eventText = delta is Map
                    ? (delta['content'] ?? '').toString()
                    : (delta ?? '').toString();
                // Always route content through the splitter, even when the
                // delta also carries a native reasoning field: some providers
                // put reasoning in `reasoning_content` *and* inline thought
                // markup in `content`, and bypassing the splitter rendered the
                // inline passage inside the answer bubble.
                final split = eventText.isEmpty
                    ? (text: eventText, reasoning: '')
                    : thinkSplitter.add(eventText);
                final answerText = split.text;
                final nativeReasoning = reasoning
                    ? (delta['reasoning_content'] ?? delta['reasoning'] ?? '')
                          .toString()
                    : '';
                final reasoningDelta = nativeReasoning + split.reasoning;
                if (answerText.isNotEmpty) sawText = true;
                final rawSources = json['sources'];
                final sources = <ChatSource>[];
                if (rawSources is List) {
                  for (final item in rawSources) {
                    if (item is Map) {
                      sources.add(
                        ChatSource.fromJson(Map<String, dynamic>.from(item)),
                      );
                    }
                  }
                }
                final event = ChatStreamEvent(
                  conversationId: id,
                  text: answerText,
                  reasoningDelta: reasoningDelta,
                  model: (json['model'] ?? '').toString(),
                  stage: stage,
                  stageStatus: stageStatus,
                  sources: sources,
                  errorCode: error == null ? null : errorCode,
                  retryable: error != null && json['retryable'] == true,
                  error: error != null
                      ? (error is Map
                                ? error['message'] ?? error['detail'] ?? error
                                : error)
                            .toString()
                      : json['interrupted'] == true
                      ? '响应已中断，请确认会话状态后重试'
                      : null,
                );
                sink.add(event);
                // The backend appends conversation metadata after the final
                // text frame. Some proxies keep that response open, so waiting
                // for EOF leaves the chat stuck in loading with a disabled
                // composer. The metadata frame is the end-of-turn marker.
                final finalMetadata =
                    id != null &&
                    eventText.isEmpty &&
                    stage == null &&
                    event.error == null &&
                    sawText;
                if (error != null ||
                    json['interrupted'] == true ||
                    json['done'] == true ||
                    finalMetadata) {
                  sink.close();
                  return;
                }
              }
            },
            handleDone: (sink) {
              final tail = thinkSplitter.flush();
              if (tail.text.isNotEmpty || tail.reasoning.isNotEmpty) {
                sink.add(
                  ChatStreamEvent(text: tail.text, reasoningDelta: tail.reasoning),
                );
              }
              if (buffer.isNotEmpty) sink.add(ChatStreamEvent(text: buffer));
              sink.close();
            },
          ),
        );
  }

  Future<List<ChatHistoryItem>> history({int limit = 20}) async {
    final result = await api.requestJson(
      '/api/v1/conversations?limit=$limit&offset=0',
    ) as Map;
    final items = <ChatHistoryItem>[];
    for (final item in (result['items'] as List? ?? const [])) {
      try {
        items.add(
          ChatHistoryItem.fromJson(Map<String, dynamic>.from(item as Map)),
        );
      } catch (_) {
        // A malformed record should not hide the rest of the history.
      }
    }
    return items;
  }

  Future<void> renameConversation(int conversationId, String title) async {
    await api.requestJson(
      '/api/v1/conversations/$conversationId',
      method: 'PATCH',
      body: {'title': title},
    );
  }

  Future<void> deleteConversation(int conversationId) async {
    await api.requestJson(
      '/api/v1/conversations/$conversationId',
      method: 'DELETE',
    );
  }

  Future<List<ChatMessage>> detail(int conversationId) async {
    final result = await api.requestJson(
      '/api/v1/conversation/history',
      method: 'POST',
      body: {'conversation_id': conversationId, 'limit': 50},
    ) as Map;
    // Each record pairs the user's prompt with the assistant's response, so
    // expand it into two messages to keep the answer visible.
    final messages = <ChatMessage>[];
    for (final item in (result['items'] as List? ?? const [])) {
      final json = Map<String, dynamic>.from(item as Map);
      final prompt = (json['prompt'] ?? '').toString();
      if (prompt.isNotEmpty) {
        messages.add(ChatMessage(text: prompt, fromUser: true));
      }
      final response = (json['response'] ?? '').toString();
      if (response.isNotEmpty) {
        final metadata = json['metadata'];
        messages.add(
          ChatMessage(
            text: response,
            fromUser: false,
            reasoning: (json['thinking'] ?? '').toString(),
            sources: _sourcesFromMetadata(metadata),
            model: metadata is Map ? (metadata['model'] ?? '').toString() : '',
          ),
        );
      }
    }
    return messages;
  }

  List<ChatSource> _sourcesFromMetadata(Object? metadata) {
    if (metadata is! Map) return const [];
    final raw = metadata['sources'];
    if (raw is! List) return const [];
    final sources = <ChatSource>[];
    for (final item in raw) {
      if (item is Map) {
        sources.add(ChatSource.fromJson(Map<String, dynamic>.from(item)));
      }
    }
    return sources;
  }
}
