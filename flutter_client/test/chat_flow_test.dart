import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show CheckedState;

import 'package:codingmatrix_desktop/application/auth_controller.dart';
import 'package:codingmatrix_desktop/application/chat_controller.dart';
import 'package:codingmatrix_desktop/infrastructure/chat/chat_client.dart';
import 'package:codingmatrix_desktop/infrastructure/chat/attachment_rules.dart';
import 'package:codingmatrix_desktop/infrastructure/chat/chat_model_store.dart';
import 'package:codingmatrix_desktop/infrastructure/auth/cloud_auth_client.dart';
import 'package:codingmatrix_desktop/domain/models/chat_models.dart';
import 'package:codingmatrix_desktop/domain/models/auth_session.dart';
import 'package:codingmatrix_desktop/presentation/chat_page.dart';
import 'package:codingmatrix_desktop/presentation/shell_scaffold.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'agent_delivery_test.dart' show DeliveryApi;
import 'auth_session_test.dart' show Fixture;
import 'module_lifecycle_test.dart' show ModuleAuth;

class UploadApi extends DeliveryApi {
  UploadApi() : super((_, _, _) async => null);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    expect(request.method, 'POST');
    expect(request.url.path, '/api/v1/files/upload');
    final multipart = request as http.MultipartRequest;
    expect(multipart.files.single.field, 'file');
    expect(multipart.files.single.filename, 'pubspec.yaml');
    expect(multipart.files.single.length, greaterThan(0));
    return http.StreamedResponse(
      Stream.value(
        utf8.encode(
          jsonEncode({
            'id': 7,
            'filename': 'pubspec.yaml',
            'file_size': 32,
            'content_type': 'text/yaml',
            'created_at': '2026-01-01T00:00:00',
            'download_url': '/api/v1/files/7/download',
          }),
        ),
      ),
      200,
    );
  }
}

class ChatApi extends DeliveryApi {
  ChatApi()
    : super((_, _, _) async => {'response': '同步回复', 'conversation_id': 8});

  final chunks = StreamController<List<int>>();
  final uploadedPaths = <String>[];
  Map<String, dynamic>? body;
  String? endpoint;
  Future<Map<String, dynamic>> Function(String)? upload;
  List<Map<String, dynamic>>? conversationItems;
  List<Map<String, dynamic>>? historyItems;
  bool throwOnHistory = false;
  int historyCalls = 0;
  bool throwOnStream = false;
  bool throwOnModels = false;
  int modelCalls = 0;
  Completer<Stream<List<int>>>? streamGate;
  Completer<Object?>? historyGate;
  Completer<Object?>? conversationGate;
  Completer<Object?>? modelGate;
  Map<String, dynamic>? syncReply;

  @override
  Future<Map<String, dynamic>> uploadFile(
    String path, {
    void Function(int sent, int total)? onProgress,
  }) async {
    uploadedPaths.add(path);
    onProgress?.call(12, 12);
    return upload == null
        ? {
            'id': 8,
            'filename': 'document.txt',
            'server_path': 'uploads/20260101/document.txt',
            'file_size': 12,
            'content_type': 'text/plain',
            'created_at': '2026-01-01T00:00:00',
            'download_url': '/api/v1/files/8/download',
          }
        : await upload!(path);
  }

  @override
  Future<Stream<List<int>>> sendJsonStream(String path, Object request) async {
    endpoint = path;
    body = request as Map<String, dynamic>;
    if (throwOnStream) throw const SocketException('connection lost');
    if (streamGate != null) return streamGate!.future;
    return chunks.stream;
  }

  @override
  Future<Object?> requestJson(
    String path, {
    String method = 'GET',
    Object? body,
    Duration? timeout,
  }) async {
    if (body is Map<String, dynamic>) this.body = body;
    endpoint = path;
    if (path == '/api/v1/models/' || path == '/api/v1/models') {
      modelCalls++;
      if (throwOnModels) throw const SocketException('models unavailable');
      if (modelGate != null) return modelGate!.future;
      return {
        'models': [
          {
            'id': 'deepseek-r1',
            'name': 'DeepSeek R1',
            'model_key': 'deepseek-ai/DeepSeek-R1-0528-Qwen3-8B',
            'description': '推理模型',
            'capabilities': ['text', 'reasoning'],
            'is_default': true,
          },
          {
            'id': 'qwen2.5-7b',
            'name': 'Qwen2.5 7B',
            'model_key': 'Qwen/Qwen2.5-7B-Instruct',
            'description': '通用模型',
            'capabilities': ['text'],
          },
        ],
      };
    }
    if (path == '/api/v1/conversation/history') {
      final payload = {
        'conversation_id': this.body!['conversation_id'],
        'items':
            conversationItems ??
            [
              {'prompt': '问题', 'response': '你好'},
            ],
      };
      if (conversationGate != null) return conversationGate!.future;
      return payload;
    }
    if (method == 'PATCH' && path.startsWith('/api/v1/conversations/')) {
      final id = int.tryParse(path.split('/').last);
      final title = (body as Map<String, dynamic>)['title'] as String;
      historyItems = [
        for (final item in historyItems ?? <Map<String, dynamic>>[])
          if (item['conversation_id'] == id)
            {...item, 'title': title}
          else
            item,
      ];
      return {'conversation_id': id, 'title': title};
    }
    if (path.startsWith('/api/v1/conversations')) {
      historyCalls++;
      if (historyGate != null) return historyGate!.future;
      if (throwOnHistory) throw const SocketException('connection lost');
      return {
        'items':
            historyItems ??
            [
              {
                'conversation_id': 42,
                'prompt': '问题',
                'created_at': '2026-11-20T03:41:00',
                'message_count': 2,
              },
            ],
      };
    }
    if (path == '/api/v1/chat' && syncReply != null) return syncReply;
    return super.requestJson(
      path,
      method: method,
      body: body,
      timeout: timeout,
    );
  }
}

class SequentialChatApi extends ChatApi {
  final turns = <List<String>>[];
  final requests = <Map<String, dynamic>>[];

  @override
  Future<Stream<List<int>>> sendJsonStream(String path, Object request) async {
    requests.add(Map<String, dynamic>.from(request as Map));
    final chunks = turns.removeAt(0);
    return Stream.fromIterable(chunks.map(utf8.encode));
  }
}

/// Keeps a single reply stream open so a test can inject chunks while the
/// assistant is still answering.
class _GatedChatApi extends ChatApi {
  _GatedChatApi(this.replyStream);

  final StreamController<List<int>> replyStream;

  @override
  Future<Stream<List<int>>> sendJsonStream(String path, Object request) async {
    return replyStream.stream;
  }
}

/// Holds the provider-key list request open so a test can observe the window
/// between tapping send and the controller recording the user bubble.
class _GatedProviderApi extends SequentialChatApi {
  final providerGate = Completer<void>();

  @override
  Future<Object?> requestJson(
    String path, {
    String method = 'GET',
    Object? body,
    Duration? timeout,
  }) async {
    if (path == '/api/v1/agent/apikeys') {
      await providerGate.future;
      return <Object?>[];
    }
    if (path == '/api/v1/agent/apikey/selection') {
      return <String, dynamic>{};
    }
    return super.requestJson(
      path,
      method: method,
      body: body,
      timeout: timeout,
    );
  }
}

/// Removes a conversation from the in-memory history on DELETE so the reload
/// after deletion reflects the server's new list.
class _DeletableHistoryApi extends SequentialChatApi {
  _DeletableHistoryApi(this.rows, {this.deleteMode = 'ok'});

  final List<Map<String, dynamic>> rows;
  final String deleteMode;

  @override
  Future<Object?> requestJson(
    String path, {
    String method = 'GET',
    Object? body,
    Duration? timeout,
  }) async {
    if (method == 'DELETE' && path.startsWith('/api/v1/conversations/')) {
      final id = int.tryParse(path.split('/').last);
      switch (deleteMode) {
        case 'notFound':
          throw CloudAuthException('会话不存在（HTTP 404）', statusCode: 404);
        case 'timeoutDeleted':
          rows.removeWhere((row) => row['conversation_id'] == id);
          throw CloudAuthException('连接中断，请求结果未知，请确认任务状态后手动恢复');
        case 'timeoutStale':
          throw CloudAuthException('连接中断，请求结果未知，请确认任务状态后手动恢复');
        default:
          rows.removeWhere((row) => row['conversation_id'] == id);
          return <String, dynamic>{};
      }
    }
    if (method == 'GET' && path.startsWith('/api/v1/conversations')) {
      return <String, dynamic>{'items': List.of(rows)};
    }
    return super.requestJson(
      path,
      method: method,
      body: body,
      timeout: timeout,
    );
  }
}

class RotatingAuth extends ModuleAuth {
  RotatingAuth(super.fixture);

  void rotateToken() {
    final current = state.session!;
    state = AuthState(
      session: AuthSession(
        username: current.username,
        permissionLevel: current.permissionLevel,
        accessTokenRef: '${current.accessTokenRef}-rotated',
      ),
    );
  }
}

/// Simulates the backend collapsing a provider outage into a generic 500 while
/// the account has no enabled dynamic provider and no reachable key store.
class _UnconfiguredApi extends DeliveryApi {
  _UnconfiguredApi(super.handle);

  @override
  Future<Stream<List<int>>> sendJsonStream(String path, Object request) async {
    throw CloudAuthException('请求失败（HTTP 500），请确认任务状态后手动恢复');
  }

  @override
  Future<Object?> requestJson(
    String path, {
    String method = 'GET',
    Object? body,
    Duration? timeout,
  }) async {
    if (path == '/api/v1/models/service-status') {
      return {
        'default_channel': {
          'available': false,
          'model_id': 'deepseek-r1',
          'model_name': 'DeepSeek R1',
        },
        'user_channels': {
          'dynamic_providers': 0,
          'usable_keys': 0,
          'invalid_keys': 0,
        },
        'configured': false,
      };
    }
    if (path == '/api/v1/providers') return <Object?>[];
    if (path == '/api/v1/agent/apikeys') {
      throw CloudAuthException('请求失败（HTTP 500），请确认任务状态后手动恢复');
    }
    return super.requestJson(
      path,
      method: method,
      body: body,
      timeout: timeout,
    );
  }
}

class TestPicker extends FilePicker {
  FilePickerResult? result;
  Completer<FilePickerResult?>? pending;
  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = true,
    int compressionQuality = 30,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) async {
    expect(allowMultiple, true);
    if (pending != null) return pending!.future;
    return result;
  }
}

class MemoryChatModelStore implements ChatModelStore {
  final Map<String, ChatModelPreference> preferences = {};
  int saves = 0;
  ChatModelPreference? get preference =>
      preferences.values.isEmpty ? null : preferences.values.last;

  @override
  Future<ChatModelPreference?> read(String scope) async => preferences[scope];

  @override
  Future<void> save(String scope, ChatModelPreference value) async {
    saves++;
    if (value.key.isEmpty) {
      preferences.remove(scope);
    } else {
      preferences[scope] = value;
    }
  }
}

class MemoryChatSearchStore implements ChatSearchStore {
  final Map<String, bool> values = {};
  int saves = 0;

  @override
  Future<bool?> read(String scope) async => values[scope];

  @override
  Future<void> save(String scope, bool enabled) async {
    saves++;
    values[scope] = enabled;
  }
}

Future<void> flush() => Future<void>.delayed(Duration.zero);

void main() {
  test('uploadFile 使用已挂载上传路由和 multipart file 字段', () async {
    final result = await UploadApi().uploadFile('pubspec.yaml');
    // Mirrors FileUploadResponse: the file path is never exposed, only filename.
    expect(result['id'], 7);
    expect(result['filename'], 'pubspec.yaml');
    expect(result['content_type'], 'text/yaml');
  });
  test('后端 choices.delta.content 契约及结束后的会话 ID', () async {
    final events = await ChatClient.parseStream(
      Stream.fromIterable([
        utf8.encode('{"choices":[{"delta":{"role":"assistant"}}]}\n'),
        utf8.encode('{"choices":[{"delta":{"content":"回答"}}]}\n'),
        utf8.encode('{"choices":[{"delta":{},"finish_reason":"stop"}]}\n'),
        utf8.encode('{"conversation_id":19}\n'),
      ]),
    ).toList();
    expect(events.map((event) => event.text).join(), '回答');
    expect(events.last.conversationId, 19);
  });

  test('后端阶段帧不进入回复正文', () async {
    final events = await ChatClient.parseStream(
      Stream.fromIterable([
        utf8.encode(
          '{"stage": "parsing", "status": "started", "filename": "a.pdf"}\n',
        ),
        utf8.encode(
          '{"stage": "answering", "status": "started", "model": "gpt", "sources": [], "search_depth": "shallow"}\n',
        ),
        utf8.encode('{"choices":[{"delta":{"content":"回答"}}]}\n'),
        utf8.encode('{"conversation_id":19}\n'),
      ]),
    ).toList();
    expect(events.map((event) => event.text).join(), '回答');
    expect(events.last.conversationId, 19);
  });

  test('深度推理增量和阶段帧提供可见状态', () async {
    final events = await ChatClient.parseStream(
      Stream.fromIterable([
        utf8.encode('{"choices":[{"delta":{"reasoning_content":"先分析问题"}}]}\n'),
        utf8.encode('{"stage":"answering","status":"started"}\n'),
        utf8.encode('{"choices":[{"delta":{"content":"4"}}]}\n'),
      ]),
    ).toList();
    expect(events.first.stage, 'reasoning');
    expect(events.first.text, isEmpty);
    expect(events[1].stage, 'answering');
    expect(events.last.text, '4');
  });

  test('思考标记混入正文时被拆到推理而不是答案气泡', () async {
    final events = await ChatClient.parseStream(
      Stream.fromIterable([
        // The model merged reasoning into the content delta instead of the
        // reasoning_content field; the answer must stay free of the thinking
        // passage and the thinking must reach the reasoning channel.
        utf8.encode(
          '{"choices":[{"delta":{"content":"<thinking>"}}]}\n',
        ),
        utf8.encode(
          '{"choices":[{"delta":{"content":"先分析题意"}}]}\n',
        ),
        utf8.encode(
          '{"choices":[{"delta":{"content":"</thinking>最终答案是 4"}}]}\n',
        ),
      ]),
    ).toList();
    expect(events.map((event) => event.text).join(), '最终答案是 4');
    expect(
      events.map((event) => event.reasoningDelta).join(),
      '先分析题意',
    );
  });

  test('思考开标签被拆到两个分片时不会漏进正文', () async {
    final events = await ChatClient.parseStream(
      Stream.fromIterable([
        utf8.encode('{"choices":[{"delta":{"content":"答案<thi"}}]}\n'),
        utf8.encode('{"choices":[{"delta":{"content":"nk>内部推理</think>结论"}}]}\n'),
      ]),
    ).toList();
    expect(events.map((event) => event.text).join(), '答案结论');
    expect(events.map((event) => event.reasoningDelta).join(), '内部推理');
  });

  test('被跳过的搜索阶段帧带回 status，避免误报正在联网', () async {
    final events = await ChatClient.parseStream(
      Stream.fromIterable([
        utf8.encode(
          '{"stage":"searching","status":"skipped","reason":"disabled"}\n',
        ),
        utf8.encode('{"stage":"answering","status":"started"}\n'),
      ]),
    ).toList();
    expect(events.first.stage, 'searching');
    expect(events.first.stageStatus, 'skipped');
    expect(events.last.stage, 'answering');
    expect(events.last.stageStatus, 'started');
  });

  test('NDJSON 跨 UTF-8 字节分片、CRLF、嵌套 delta 与无尾换行', () async {
    final input =
        '${jsonEncode({'conversation_id': 42})}\r\n'
        '${jsonEncode({
          'delta': {'content': '你好{"x"}'},
        })}\r\n'
        '${jsonEncode({'content': '世界'})}';
    final events = await ChatClient.parseStream(
      Stream.fromIterable(utf8.encode(input).map((byte) => [byte])),
    ).toList();
    expect(events.first.conversationId, 42);
    expect(events.map((event) => event.text).join(), '你好{"x"}世界');
  });

  test('普通文本立即增量输出并保留代码及换行，识别末尾元数据', () async {
    final chunks = StreamController<List<int>>();
    final events = <String>[];
    int? conversationId;
    final subscription = ChatClient.parseStream(chunks.stream).listen((event) {
      events.add(event.text);
      conversationId = event.conversationId ?? conversationId;
    });
    chunks.add(utf8.encode('第一段\n'));
    await flush();
    expect(events.join(), '第一段\n');
    chunks.add(
      utf8.encode('代码 { return 1; }\n{"foo": 2}尾部{"conversation_id": 9}\n'),
    );
    final done = subscription.asFuture<void>();
    await chunks.close();
    await done;
    expect(events.join(), '第一段\n代码 { return 1; }\n{"foo": 2}尾部');
    expect(conversationId, 9);
  });

  test('纯文本回复后的会话元数据也会立即结束流', () async {
    final chunks = StreamController<List<int>>();
    final result = ChatClient.parseStream(chunks.stream).toList();
    chunks.add(utf8.encode('回答\n{"conversation_id": 5}\n'));

    final events = await result.timeout(const Duration(seconds: 1));

    expect(events.map((event) => event.text).join(), '回答\n');
    expect(events.last.conversationId, 5);
    await chunks.close();
  });

  test('错误事件保留已收文本并终止后续内容', () async {
    final events = await ChatClient.parseStream(
      Stream.value(
        utf8.encode(
          '{"delta":"部分"}\n{"error":{"message":"额度不足"},"conversation_id":3}\n{"delta":"忽略"}',
        ),
      ),
    ).toList();
    expect(events.map((event) => event.text).join(), '部分');
    expect(events.last.error, '额度不足');
    expect(events.last.conversationId, 3);
  });

  test('错误事件携带错误码与可重试标记', () async {
    final events = await ChatClient.parseStream(
      Stream.value(
        utf8.encode(
          '{"error":"鉴权失败","code":"provider_auth_failed","retryable":false}\n',
        ),
      ),
    ).toList();
    expect(events.last.error, '鉴权失败');
    expect(events.last.errorCode, 'provider_auth_failed');
    expect(events.last.retryable, isFalse);
  });

  test('字符串流接口保持兼容并将服务错误转成异常', () async {
    final api = ChatApi();
    final result = ChatClient(api).stream(prompt: '你好').toList();
    api.chunks.add(utf8.encode('{"error":"失败"}\n'));
    await expectLater(result, throwsStateError);
    await api.chunks.close();
  });

  late ChatApi api;
  late ProviderContainer container;
  late ChatController controller;
  late TestPicker picker;
  setUp(() {
    picker = TestPicker();
    FilePicker.platform = picker;
    api = ChatApi();
    container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    controller = container.read(chatControllerProvider.notifier);
  });
  tearDown(() {
    container.dispose();
    unawaited(api.chunks.close());
  });

  testWidgets('空会话展示引导而不是空白页', (tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('chatEmptyState')), findsOneWidget);
    expect(find.text('开始新的对话'), findsOneWidget);
    expect(find.textContaining('输入问题或上传附件'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test('同步调用支持上传附件和既有 files 参数', () async {
    await controller.send(
      '分析',
      filePaths: ['/tmp/a.txt'],
      files: [
        {
          'server_path': 'uploads/old.txt',
          'name': 'old.txt',
          'type': 'text/plain',
        },
      ],
    );
    expect(api.body!['stream'], false);
    expect((api.body!['files'] as List).last, {
      'server_path': 'uploads/20260101/document.txt',
      'name': 'document.txt',
      'type': 'text/plain',
    });
    expect((api.body!['files'] as List), hasLength(2));
    expect(container.read(chatControllerProvider).messages.last.text, '同步回复');
  });

  test('同步响应携带后端错误时展示原文且不追加空回复', () async {
    api.syncReply = {
      'response': '',
      'conversation_id': null,
      'error': 'AI 生成响应为空，未保存历史记录',
    };
    await controller.send('问题');
    final state = container.read(chatControllerProvider);
    expect(state.error, 'AI 生成响应为空，未保存历史记录');
    expect(state.loading, false);
    expect(state.messages, hasLength(1));
    expect(state.messages.single.fromUser, true);
  });

  test('流式请求上传映射、增量更新及会话续接', () async {
    final pending = controller.send(
      '分析',
      streaming: true,
      filePaths: ['/tmp/a.txt'],
      model: 'model',
      reasoning: true,
      search: false,
    );
    await flush();
    expect(api.endpoint, '/api/v1/chat');
    expect(api.body!['stream'], true);
    expect(api.body!['model'], 'model');
    expect(api.body!['use_reasoning'], true);
    expect(api.body!['search_mode'], 'off');
    expect(api.uploadedPaths, ['/tmp/a.txt']);
    expect((api.body!['files'] as List).single, {
      'server_path': 'uploads/20260101/document.txt',
      'name': 'document.txt',
      'type': 'text/plain',
    });
    api.chunks.add(utf8.encode('{"conversation_id":42}\n{"delta":"你好"}\n'));
    await flush();
    expect(container.read(chatControllerProvider).messages.last.text, '你好');
    expect(container.read(chatControllerProvider).loading, true);
    await api.chunks.close();
    await pending;
    await controller.send('继续');
    expect(api.body!['conversation_id'], 42);
  });

  test('联网开关开启时请求搜索模式为自动判断而非强制搜索', () async {
    final pending = controller.send(
      '13×13 等于多少',
      streaming: true,
      search: true,
    );
    await flush();
    expect(api.body!['search_mode'], 'auto');
    expect(api.body!.containsKey('enable_search'), isFalse);
    await api.chunks.close();
    await pending;
  });

  test('搜索被跳过时阶段保持为空，不显示正在联网搜索', () async {
    final pending = controller.send('12×12 等于多少', streaming: true);
    await flush();
    api.chunks.add(
      utf8.encode(
        '{"stage":"searching","status":"skipped","reason":"disabled"}\n',
      ),
    );
    await flush();
    expect(container.read(chatControllerProvider).stage, isNull);

    api.chunks.add(utf8.encode('{"stage":"answering","status":"started"}\n'));
    await flush();
    expect(container.read(chatControllerProvider).stage, 'answering');
    await api.chunks.close();
    await pending;
  });

  test('会话元数据到达即结束流并恢复可发送状态', () async {
    final pending = controller.send('问题', streaming: true);
    await flush();
    api.chunks.add(utf8.encode('{"delta":"回答"}\n{"conversation_id":42}\n'));

    await pending.timeout(const Duration(seconds: 1));

    final state = container.read(chatControllerProvider);
    expect(state.messages.last.text, '回答');
    expect(state.conversationId, 42);
    expect(state.loading, false);
    expect(state.stage, isNull);
  });

  test('上传失败或缺少路径时停止发送并退出忙碌状态', () async {
    api.upload = (_) async => {'name': 'a.txt'};
    await controller.send('分析', streaming: true, filePaths: ['/tmp/a.txt']);
    expect(api.body, isNull);
    expect(container.read(chatControllerProvider).error, contains('文件名'));
    expect(container.read(chatControllerProvider).loading, false);
    expect(container.read(chatControllerProvider).uploading, false);
    api.upload = (_) async => throw StateError('上传失败');
    await controller.send('分析', filePaths: ['/tmp/a.txt']);
    expect(container.read(chatControllerProvider).error, contains('上传失败'));
  });

  test('附件被后端 4xx 拒绝时移除乐观气泡且不提供重试', () async {
    api.upload = (_) async =>
        throw CloudAuthException('不支持的文件类型：.apk（HTTP 400）', statusCode: 400);
    await controller.send('分析', streaming: true, filePaths: ['/tmp/a.apk']);
    final state = container.read(chatControllerProvider);
    // The turn never started, so the user bubble must not linger as a
    // duplicate that a resend can add to.
    expect(state.messages, isEmpty);
    expect(state.errorCode, 'attachment_rejected');
    expect(state.error, contains('不支持的文件类型'));
    expect(state.retryable, isFalse);
    expect(state.loading, isFalse);
    expect(state.uploading, isFalse);
    expect(api.body, isNull);
  });

  test('附件上传网络失败保留可重试并回退乐观气泡', () async {
    api.upload = (_) async => throw CloudAuthException('上传中断，请检查网络后重试');
    await controller.send('分析', streaming: true, filePaths: ['/tmp/a.txt']);
    final state = container.read(chatControllerProvider);
    expect(state.messages, isEmpty);
    expect(state.errorCode, 'attachment_upload_failed');
    expect(state.retryable, isTrue);
  });

  test('上传附件时记录发送进度供加载文案显示百分比', () async {
    final upload = Completer<Map<String, dynamic>>();
    api.upload = (_) => upload.future;
    final pending = controller.send(
      '分析',
      streaming: true,
      filePaths: ['/tmp/a.txt'],
    );
    expect(container.read(chatControllerProvider).uploading, isTrue);
    expect(container.read(chatControllerProvider).uploadProgress, 0);
    controller.cancel();
    await pending;
    upload.complete({'filename': 'document.txt'});
  });

  test('上传中取消时提示附件未上传完成并把气泡附件标记为已取消', () async {
    final upload = Completer<Map<String, dynamic>>();
    api.upload = (_) => upload.future;
    final pending = controller.send(
      '分析',
      streaming: true,
      filePaths: ['/tmp/a.txt'],
      fileNames: ['a.txt'],
    );
    expect(container.read(chatControllerProvider).uploading, isTrue);
    controller.cancel();
    await pending;
    final state = container.read(chatControllerProvider);
    expect(state.cancelled, isTrue);
    expect(state.cancelledDuringUpload, isTrue);
    // No reply text ever arrived, so the generic "received content" copy is
    // wrong; the attachment status is the useful signal.
    expect(state.cancelledWithContent, isFalse);
    final userBubble = state.messages.first;
    expect(userBubble.attachments, ['a.txt']);
    expect(userBubble.attachmentStatus, ChatAttachmentStatus.cancelled);
    upload.complete({'filename': 'document.txt'});
  });

  test('取消流会取消订阅并保留部分内容', () async {
    var cancelled = false;
    api.chunks.onCancel = () => cancelled = true;
    final pending = controller.send('问题', streaming: true);
    await flush();
    api.chunks.add(utf8.encode('部分内容'));
    await flush();
    controller.cancel();
    await pending;
    await flush();
    expect(cancelled, true);
    expect(container.read(chatControllerProvider).cancelled, true);
    expect(container.read(chatControllerProvider).loading, false);
    expect(container.read(chatControllerProvider).messages.last.text, '部分内容');
    controller.reset();
    api.chunks.add(utf8.encode('旧响应'));
    await flush();
    expect(container.read(chatControllerProvider).messages, isEmpty);
  });

  test('取消失败的流不会让取消操作抛出', () async {
    api.chunks.onCancel = () => throw const SocketException('connection lost');
    final pending = controller.send('问题', streaming: true);
    await flush();
    api.chunks.add(utf8.encode('部分内容'));
    await flush();
    controller.cancel();
    await pending;
    await flush();
    final state = container.read(chatControllerProvider);
    expect(state.cancelled, true);
    expect(state.loading, false);
    expect(state.messages.last.text, '部分内容');
  });

  test('切账号后晚到的聊天流不会写入新账号', () async {
    final fixture = Fixture();
    fixture.business = (_) async => http.Response('{}', 200);
    container.dispose();
    container = ProviderContainer(
      overrides: [
        credentialStoreProvider.overrideWithValue(fixture.store),
        httpClientProvider.overrideWithValue(fixture.transport),
        cloudAuthClientProvider.overrideWithValue(fixture.auth),
        authenticatedClientProvider.overrideWithValue(api),
      ],
    );
    final auth = container.read(authControllerProvider.notifier);
    await Future<void>.delayed(Duration.zero);
    await auth.login(email: 'alice@example.com', password: 'test-password');
    unawaited(
      container
          .read(chatControllerProvider.notifier)
          .send('你好', streaming: true),
    );
    await flush();
    api.chunks.add(utf8.encode('部分内容'));
    await flush();
    await auth.logout();
    api.chunks.add(utf8.encode('旧账号回复'));
    await flush();
    final state = container.read(chatControllerProvider);
    expect(state.messages, isEmpty);
    expect(state.loading, false);
  });

  test('上传期间取消及重置后忽略晚到的上传结果', () async {
    final upload = Completer<Map<String, dynamic>>();
    api.upload = (_) => upload.future;
    final pending = controller.send(
      '问题',
      streaming: true,
      filePaths: ['/tmp/a.txt'],
    );
    expect(container.read(chatControllerProvider).uploading, true);
    controller.cancel();
    await pending;
    controller.reset();
    upload.complete({
      'id': 9,
      'filename': 'a.txt',
      'content_type': 'text/plain',
    });
    await pending;
    expect(api.body, isNull);
    expect(container.read(chatControllerProvider).messages, isEmpty);
  });

  test('流断线保留部分内容并显示错误', () async {
    final pending = controller.send('问题', streaming: true);
    await flush();
    api.chunks.add(utf8.encode('部分内容'));
    api.chunks.addError(StateError('连接中断'));
    await pending;
    final state = container.read(chatControllerProvider);
    expect(state.error, contains('连接中断'));
    expect(state.messages.last.text, '部分内容');
    expect(state.loading, false);
  });

  test('流正常结束但没有正文时给出明确错误', () async {
    final pending = controller.send('问题', streaming: true);
    await flush();
    await api.chunks.close();
    await pending;
    final state = container.read(chatControllerProvider);
    expect(state.loading, false);
    expect(state.error, '未获取到回复，点击重试');
    expect(state.errorCode, 'empty_response');
    expect(state.retryable, isTrue);
    expect(state.messages.single.fromUser, true);
  });

  test('发送中切换到另一会话后忽略旧流', () async {
    final pending = controller.send('当前问题', streaming: true);
    await flush();
    api.chunks.add(utf8.encode('{"conversation_id":1}\n{"delta":"旧回复"}\n'));
    await flush();
    expect(container.read(chatControllerProvider).messages.last.text, '旧回复');

    api.conversationItems = [
      {'prompt': '另一会话', 'response': '历史回答'},
    ];
    await controller.loadConversation(
      const ChatHistoryItem(id: 99, title: '另一会话'),
    );
    api.chunks.add(utf8.encode('{"delta":"不应写入"}\n'));
    await flush();
    await pending;

    final state = container.read(chatControllerProvider);
    expect(state.conversationId, 99);
    expect(state.loading, false);
    expect(state.messages.map((message) => message.text), ['另一会话', '历史回答']);
  });

  test('发送完成后退出再进入会从详情恢复消息', () async {
    final pending = controller.send('问题', streaming: true);
    await flush();
    api.chunks.add(utf8.encode('{"conversation_id":42}\n{"delta":"你好"}\n'));
    await api.chunks.close();
    await pending;
    expect(container.read(chatControllerProvider).conversationId, 42);
    expect(container.read(chatControllerProvider).messages.last.text, '你好');

    container.dispose();
    final returning = ChatApi();
    returning.conversationItems = [
      {'prompt': '问题', 'response': '你好'},
    ];
    container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(returning)],
    );
    api = returning;
    controller = container.read(chatControllerProvider.notifier);

    expect(container.read(chatControllerProvider).messages, isEmpty);
    await controller.loadConversation(
      const ChatHistoryItem(id: 42, title: '问题'),
    );
    final state = container.read(chatControllerProvider);
    expect(state.conversationId, 42);
    expect(state.loading, false);
    expect(state.messages.map((message) => message.text), ['问题', '你好']);
    expect(state.messages.first.fromUser, true);
    expect(state.messages.last.fromUser, false);
  });

  testWidgets('选择多个附件、去重、移除、上传并展示流式内容及取消', (tester) async {
    picker.result = FilePickerResult([
      PlatformFile(name: 'a.txt', path: '/tmp/a.txt', size: 10),
      PlatformFile(name: 'b.txt', path: '/tmp/b.txt', size: 20),
    ]);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.tap(find.byKey(const Key('chatAttachButton')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('chatAttachButton')));
    await tester.pumpAndSettle();
    expect(find.byType(InputChip), findsNWidgets(2));
    final chip = find.widgetWithText(InputChip, 'b.txt');
    await tester.tap(
      find.descendant(of: chip, matching: find.byType(Icon)).last,
    );
    await tester.pumpAndSettle();
    expect(find.text('b.txt'), findsNothing);
    await tester.enterText(find.byKey(const Key('chatPromptField')), '分析附件');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pumpAndSettle();
    expect(api.uploadedPaths, ['/tmp/a.txt']);
    api.chunks.add(utf8.encode('回答'));
    await tester.pumpAndSettle();
    expect(find.text('回答'), findsOneWidget);
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pumpAndSettle();
    expect(find.text('已取消，已接收的内容已保留'), findsOneWidget);
    expect(find.text('a.txt'), findsOneWidget);
    // 取消提示是一次性提示，4 秒后自动收起。
    await tester.pump(const Duration(seconds: 4));
    expect(find.text('已取消，已接收的内容已保留'), findsNothing);
  });

  testWidgets('上传错误保留输入和附件，空白消息不会上传', (tester) async {
    picker.result = FilePickerResult([
      PlatformFile(name: 'a.txt', path: '/tmp/a.txt', size: 10),
    ]);
    api.upload = (_) async => throw StateError('上传失败');
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.tap(find.byKey(const Key('chatAttachButton')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pumpAndSettle();
    expect(api.uploadedPaths, isEmpty);
    await tester.enterText(find.byKey(const Key('chatPromptField')), '分析');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pumpAndSettle();
    expect(find.textContaining('上传失败'), findsOneWidget);
    expect(find.text('a.txt'), findsOneWidget);
    expect(
      tester
          .widget<TextField>(find.byKey(const Key('chatPromptField')))
          .controller!
          .text,
      '分析',
    );
  });

  testWidgets('空输入点多下发送都会提示且不发请求', (tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    // 模拟真机连点三次发送箭头，每次都应给出可读提示。
    for (var i = 0; i < 3; i++) {
      await tester.tap(find.byKey(const Key('chatSendButton')));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('请先输入消息内容'), findsWidgets);
    }
    // 提示同时是输入框的行内错误，键盘/外壳都挡不住；输入内容后立即清除。
    expect(
      tester
          .widget<TextField>(find.byKey(const Key('chatPromptField')))
          .decoration!
          .errorText,
      '请先输入消息内容',
    );
    await tester.enterText(find.byKey(const Key('chatPromptField')), '你好');
    await tester.pump();
    expect(
      tester
          .widget<TextField>(find.byKey(const Key('chatPromptField')))
          .decoration!
          .errorText,
      isNull,
    );
    await tester.enterText(find.byKey(const Key('chatPromptField')), '');
    await tester.pump();
    // 空输入不应发请求：endpoint 只有真正发送时才会被写入。
    expect(api.endpoint, isNull);
    expect(
      tester
          .widget<TextField>(find.byKey(const Key('chatPromptField')))
          .controller!
          .text,
      isEmpty,
    );
  });

  testWidgets('工作台外壳内空输入发送也能看到提示', (tester) async {
    // 真机上聊天页嵌在 ShellScope + 外层 Scaffold 的 IndexedStack 里，
    // 页面自身不再提供 Scaffold。用独立 MaterialApp(home: ChatPage())
    // 测不出这一层，因此这里复刻外壳结构，确认 SnackBar 仍可见。
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: Scaffold(
            body: ShellScope(
              child: IndexedStack(index: 0, children: const [ChatPage()]),
            ),
          ),
        ),
      ),
    );
    for (var i = 0; i < 3; i++) {
      await tester.tap(find.byKey(const Key('chatSendButton')));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('请先输入消息内容'), findsWidgets);
    }
    expect(api.endpoint, isNull);
  });

  testWidgets('发送后立即清空输入框并释放焦点', (tester) async {
    final gate = Completer<Stream<List<int>>>();
    api.streamGate = gate;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('chatPromptField')), '第一句');
    final field = tester.widget<TextField>(
      find.byKey(const Key('chatPromptField')),
    );
    expect(field.focusNode?.hasFocus, isTrue);

    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();

    expect(field.controller?.text, isEmpty);
    expect(field.focusNode?.hasFocus, isFalse);

    gate.complete(api.chunks.stream);
    api.chunks.add(utf8.encode('{"delta":"回答"}\n'));
    await api.chunks.close();
    await tester.pumpAndSettle();
  });

  testWidgets('点击输入框标题区域也能获得焦点', (tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.pumpAndSettle();
    final prompt = find.byKey(const Key('chatPromptField'));
    final rect = tester.getRect(prompt);

    await tester.tapAt(Offset(rect.left + 8, rect.top + 8));
    await tester.pump();

    expect(tester.widget<TextField>(prompt).focusNode?.hasFocus, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('回复完成但连接未关闭时输入框恢复可用', (tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('chatPromptField')), '第一轮');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();

    api.chunks.add(utf8.encode('{"delta":"回答"}\n{"conversation_id":42}\n'));
    await tester.pump();
    await tester.pump();

    expect(find.text('回答'), findsOneWidget);
    expect(container.read(chatControllerProvider).loading, isFalse);
    final prompt = find.byKey(const Key('chatPromptField'));
    expect(tester.widget<TextField>(prompt).enabled, isTrue);
    await tester.tapAt(tester.getTopLeft(prompt) + const Offset(8, 8));
    await tester.pump();
    expect(tester.widget<TextField>(prompt).focusNode?.hasFocus, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('模型字段只能从模型列表选择并提交对应 Key', (tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byKey(const Key('chatModelField')),
        matching: find.byType(EditableText),
      ),
      findsNothing,
    );

    await tester.tap(find.byKey(const Key('chatModelField')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('chatModelOption_qwen2.5-7b')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('chatPromptField')), '问题');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();

    expect(api.body!['model'], 'Qwen/Qwen2.5-7B-Instruct');
    api.chunks.add(utf8.encode('{"delta":"回答"}\n{"conversation_id":42}\n'));
    await tester.pumpAndSettle();
  });

  testWidgets('模型选择器打开立即反馈加载状态并可直接选择', (tester) async {
    api.modelGate = Completer<Object?>();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );

    await tester.tap(find.byKey(const Key('chatModelField')));
    await tester.pump();

    expect(find.byKey(const Key('chatModelLoading')), findsOneWidget);
    expect(find.text('正在加载模型列表'), findsOneWidget);

    api.modelGate!.complete({
      'models': [
        {
          'id': 'qwen2.5-7b',
          'name': 'Qwen2.5 7B',
          'model_key': 'Qwen/Qwen2.5-7B-Instruct',
          'description': '通用模型',
          'capabilities': ['text'],
        },
      ],
    });
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('chatModelOption_qwen2.5-7b')), findsOneWidget);
    await tester.tap(find.byKey(const Key('chatModelOption_qwen2.5-7b')));
    await tester.pumpAndSettle();

    expect(
      tester.widget<Text>(find.byKey(const Key('chatModelLabel'))).data,
      'Qwen2.5 7B',
    );
  });

  testWidgets('模型列表加载失败时可重试且不会静默禁用选择器', (tester) async {
    api.throwOnModels = true;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );

    await tester.tap(find.byKey(const Key('chatModelField')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('chatModelError')), findsOneWidget);
    expect(find.text('模型列表加载失败'), findsOneWidget);
    expect(find.byKey(const Key('chatModelReload')), findsOneWidget);

    api.throwOnModels = false;
    await tester.tap(find.byKey(const Key('chatModelReload')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('chatModelOption_qwen2.5-7b')), findsOneWidget);
  });

  testWidgets('模型选择器位于系统底部安全区上方', (tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    tester.view.padding = const FakeViewPadding(bottom: 48);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPadding);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.pumpAndSettle();

    final field = tester.getRect(find.byKey(const Key('chatModelField')));
    expect(field.bottom, lessThanOrEqualTo(640 - 48));

    await tester.tap(find.byKey(const Key('chatModelField')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('chatModelOptionAuto')), findsOneWidget);
  });

  testWidgets('发送失败后输入框保持清空且重试不会重复用户消息', (tester) async {
    api.throwOnStream = true;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('chatPromptField')), '第一句');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();
    await tester.pump();
    await tester.pump();

    final field = tester.widget<TextField>(
      find.byKey(const Key('chatPromptField')),
    );
    expect(field.controller?.text, isEmpty);
    expect(find.byKey(const Key('chatRetryButton')), findsOneWidget);

    await tester.tap(find.byKey(const Key('chatRetryButton')));
    await tester.pump();
    await tester.pump();
    await tester.pump();

    final userMessages = container
        .read(chatControllerProvider)
        .messages
        .where((message) => message.fromUser)
        .toList();
    expect(userMessages, hasLength(1));
    expect(userMessages.single.text, '第一句');
  });

  testWidgets('鉴权失败展示错误码与 Provider 授权入口', (tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('chatPromptField')), '问题');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();
    api.chunks.add(
      utf8.encode(
        '{"error":"鉴权失败","code":"provider_auth_failed","retryable":false}\n',
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.text('错误码：provider_auth_failed'), findsOneWidget);
    expect(
      find.byKey(const Key('modelServiceAuthorizeButton')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('手机键盘弹出时错误提示不会把输入框挤出屏幕', (tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetViewInsets);
    api.throwOnStream = true;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('chatPromptField')), '问题');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pumpAndSettle();
    expect(find.textContaining('connection lost'), findsOneWidget);

    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await tester.tap(find.byKey(const Key('chatPromptField')));
    await tester.pumpAndSettle();

    final sendButton = tester.getBottomLeft(
      find.byKey(const Key('chatSendButton')),
    );
    expect(sendButton.dy, lessThanOrEqualTo(340));
    expect(tester.takeException(), isNull);
  });

  testWidgets('发送完成后从历史切换到另一会话', (tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('chatPromptField')), '当前问题');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();
    api.chunks.add(utf8.encode('{"conversation_id":1}\n{"delta":"旧回复"}\n'));
    await tester.pump();
    await api.chunks.close();
    await tester.pumpAndSettle();
    expect(find.text('旧回复'), findsOneWidget);

    api.historyItems = [
      {'conversation_id': 99, 'prompt': '历史标题'},
    ];
    api.conversationItems = [
      {'prompt': '历史用户', 'response': '历史回答'},
    ];
    await tester.tap(find.byKey(const Key('chatHistoryButton')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('历史标题'));
    await tester.pumpAndSettle();
    expect(find.text('历史回答'), findsOneWidget);
    expect(find.text('历史用户'), findsOneWidget);
    expect(find.text('旧回复'), findsNothing);
  });

  testWidgets('切换到历史会话会清空未发送草稿', (tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('chatPromptField')),
      'DRAFT-XYZ',
    );
    expect(
      tester
          .widget<TextField>(find.byKey(const Key('chatPromptField')))
          .controller
          ?.text,
      'DRAFT-XYZ',
    );

    api.historyItems = [
      {'conversation_id': 99, 'prompt': 'nobel 会话'},
    ];
    api.conversationItems = [
      {'prompt': 'nobel 用户', 'response': 'nobel 回答'},
    ];
    await tester.tap(find.byKey(const Key('chatHistoryButton')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('nobel 会话'));
    await tester.pumpAndSettle();

    // 上一会话的未发送草稿不得带入当前会话，避免误发到错误会话。
    expect(
      tester
          .widget<TextField>(find.byKey(const Key('chatPromptField')))
          .controller
          ?.text,
      isEmpty,
    );
    expect(find.text('nobel 回答'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('新建会话会清空未发送草稿', (tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('chatPromptField')),
      'DRAFT-XYZ',
    );

    await tester.tap(find.byKey(const Key('newChatButton')));
    await tester.pumpAndSettle();

    expect(
      tester
          .widget<TextField>(find.byKey(const Key('chatPromptField')))
          .controller
          ?.text,
      isEmpty,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('切换账号清空聊天草稿和附件', (tester) async {
    final auth = ModuleAuth(Fixture())..switchAccount('alice');
    final scoped = ProviderContainer(
      overrides: [
        authControllerProvider.overrideWith((_) => auth),
        authenticatedClientProvider.overrideWithValue(api),
      ],
    );
    addTearDown(scoped.dispose);
    picker.result = FilePickerResult([
      PlatformFile(name: 'a.txt', path: '/tmp/a.txt', size: 1),
    ]);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: scoped,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('chatAttachButton')));
    await tester.pump();
    expect(find.text('a.txt'), findsOneWidget);
    await tester.enterText(find.byKey(const Key('chatPromptField')), '草稿内容');
    await tester.tap(find.byKey(const Key('chatModelField')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('chatModelOption_qwen2.5-7b')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilterChip, '深度推理'));
    await tester.pump();

    auth.switchAccount('bob');
    await tester.pumpAndSettle();

    expect(find.text('a.txt'), findsNothing);
    expect(
      tester
          .widget<TextField>(find.byKey(const Key('chatPromptField')))
          .controller
          ?.text,
      isEmpty,
    );
    expect(
      tester.widget<Text>(find.byKey(const Key('chatModelLabel'))).data,
      '自动选择',
    );
    expect(
      tester
          .widget<FilterChip>(find.widgetWithText(FilterChip, '深度推理'))
          .selected,
      isFalse,
    );
  });

  testWidgets('切换账号后旧账号选择的附件不会写入新账号', (tester) async {
    final auth = ModuleAuth(Fixture())..switchAccount('alice');
    final scoped = ProviderContainer(
      overrides: [
        authControllerProvider.overrideWith((_) => auth),
        authenticatedClientProvider.overrideWithValue(api),
      ],
    );
    addTearDown(scoped.dispose);
    picker.pending = Completer<FilePickerResult?>();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: scoped,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('chatAttachButton')));
    await tester.pump();

    auth.switchAccount('bob');
    await tester.pump();
    await tester.pump();

    picker.pending!.complete(
      FilePickerResult([
        PlatformFile(name: 'old.txt', path: '/tmp/old.txt', size: 1),
      ]),
    );
    await tester.pumpAndSettle();

    expect(find.text('old.txt'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('发送完成后退出再进入仍显示当前会话', (tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('chatPromptField')), '问题');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();
    api.chunks.add(utf8.encode('{"conversation_id":42}\n{"delta":"你好"}\n'));
    await tester.pump();
    await api.chunks.close();
    await tester.pumpAndSettle();
    expect(find.text('你好'), findsOneWidget);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: Text('离开聊天'))),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('你好'), findsNothing);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('你好'), findsOneWidget);
    expect(find.text('问题'), findsOneWidget);
  });

  testWidgets('助手回复按 Markdown 渲染，用户消息保持原文', (tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('chatPromptField')), '**问题**');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();
    api.chunks.add(
      utf8.encode(
        '${jsonEncode({'conversation_id': 42})}\n'
        '${jsonEncode({'delta': '## 总结\n\n**重点**和`代码`\n\n- 项目一\n- 项目二\n'})}\n',
      ),
    );
    await tester.pump();
    await api.chunks.close();
    await tester.pumpAndSettle();

    expect(find.text('**问题**'), findsOneWidget);
    expect(find.text('总结'), findsOneWidget);
    expect(find.text('重点和代码'), findsOneWidget);
    expect(find.text('项目一'), findsOneWidget);
    expect(find.text('项目二'), findsOneWidget);
    expect(find.textContaining('##'), findsNothing);
  });

  test('流式阶段帧解析参考来源', () async {
    final events = await ChatClient.parseStream(
      Stream.fromIterable([
        utf8.encode(
          '${jsonEncode({
            'stage': 'answering',
            'status': 'completed',
            'sources': [
              {'kind': 'file', 'title': '报告.pdf'},
              {'title': 'Flutter 文档', 'url': 'https://flutter.dev', 'snippet': '官方文档'},
            ],
          })}\n',
        ),
        utf8.encode('{"choices":[{"delta":{"content":"回答"}}]}\n'),
      ]),
    ).toList();
    final sources = events.first.sources;
    expect(sources, hasLength(2));
    expect(sources.first.isFile, isTrue);
    expect(sources.first.title, '报告.pdf');
    expect(sources.last.isFile, isFalse);
    expect(sources.last.url, 'https://flutter.dev');
  });

  testWidgets('助手回复展示可折叠的参考来源', (tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('chatPromptField')), '搜索');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();
    api.chunks.add(
      utf8.encode(
        '${jsonEncode({
          'stage': 'answering',
          'status': 'completed',
          'sources': [
            {'kind': 'file', 'title': '报告.pdf'},
            {'title': 'Flutter 文档', 'url': 'https://flutter.dev', 'snippet': '官方文档'},
          ],
        })}\n'
        '${jsonEncode({
          'choices': [
            {
              'delta': {'content': '回答'},
            },
          ],
        })}\n',
      ),
    );
    await tester.pump();
    await api.chunks.close();
    await tester.pumpAndSettle();

    expect(find.text('参考来源 1 · 附件 1'), findsOneWidget);
    expect(find.text('Flutter 文档'), findsNothing);
    await tester.tap(find.text('参考来源 1 · 附件 1'));
    await tester.pumpAndSettle();
    expect(find.text('附件 · 1'), findsOneWidget);
    expect(find.text('网页 · 1'), findsOneWidget);
    expect(find.text('报告.pdf'), findsOneWidget);
    expect(find.text('Flutter 文档'), findsOneWidget);
    expect(find.text('网页'), findsOneWidget);
    expect(find.text('附件'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('仅附件来源显示参考附件而不是联网参考来源', (tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('chatPromptField')), '描述图片');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();
    api.chunks.add(
      utf8.encode(
        '${jsonEncode({
          'stage': 'answering',
          'status': 'completed',
          'sources': [
            {'kind': 'file', 'title': 'test.png'},
          ],
        })}\n'
        '${jsonEncode({
          'choices': [
            {
              'delta': {'content': '一张截图'},
            },
          ],
        })}\n',
      ),
    );
    await tester.pump();
    await api.chunks.close();
    await tester.pumpAndSettle();

    expect(find.text('参考附件 1'), findsOneWidget);
    expect(find.textContaining('参考来源'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('附件解析超过一秒后显示已用时长', (tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('chatPromptField')), '看图');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();

    api.chunks.add(
      utf8.encode(
        '${jsonEncode({'stage': 'parsing', 'status': 'started', 'filename': 'test.png'})}\n',
      ),
    );
    await tester.pump();
    expect(find.text('正在解析附件…'), findsOneWidget);
    // The server can spend tens of seconds in the vision model with no
    // progress events; the counter proves the app is still working.
    await tester.pump(const Duration(seconds: 2));
    expect(find.text('正在解析附件… 已用 2 秒'), findsOneWidget);

    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();
    await tester.pump(const Duration(seconds: 4));
    expect(tester.takeException(), isNull);
  });

  testWidgets('深度推理结束后默认折叠，可手动展开', (tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('chatPromptField')), '思考');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();
    api.chunks.add(
      utf8.encode(
        '${jsonEncode({
          'choices': [
            {
              'delta': {'reasoning_content': '先拆解问题'},
            },
          ],
        })}\n'
        '${jsonEncode({
          'choices': [
            {
              'delta': {'content': '最终答案'},
            },
          ],
        })}\n',
      ),
    );
    await tester.pump();
    await api.chunks.close();
    await tester.pumpAndSettle();

    expect(find.text('深度思考过程'), findsOneWidget);
    expect(find.text('最终答案'), findsOneWidget);
    expect(find.text('先拆解问题'), findsNothing);
    await tester.tap(find.text('深度思考过程'));
    await tester.pumpAndSettle();
    expect(find.text('先拆解问题'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test('历史回放从详情恢复推理与参考来源', () async {
    api.conversationItems = [
      {
        'prompt': '问题',
        'response': '历史回答',
        'thinking': '历史思考',
        'metadata': {
          'sources': [
            {'title': '来源页', 'url': 'https://example.com'},
          ],
          'model': 'deepseek-ai/DeepSeek-R1-0528-Qwen3-8B',
        },
      },
    ];
    await controller.loadConversation(
      const ChatHistoryItem(id: 42, title: '问题'),
    );
    final reply = container.read(chatControllerProvider).messages.last;
    expect(reply.reasoning, '历史思考');
    expect(reply.sources.single.title, '来源页');
    expect(reply.sources.single.url, 'https://example.com');
    expect(reply.model, 'deepseek-ai/DeepSeek-R1-0528-Qwen3-8B');
  });

  testWidgets('流式回复记录服务端实际使用的模型并展示', (tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('chatPromptField')), '用自动模型');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();
    api.chunks.add(
      utf8.encode(
        '${jsonEncode({'stage': 'answering', 'status': 'started', 'model': 'Qwen/Qwen2.5-7B-Instruct'})}\n',
      ),
    );
    api.chunks.add(
      utf8.encode(
        '${jsonEncode({
          'choices': [
            {
              'delta': {'content': '自动回复'},
            },
          ],
        })}\n',
      ),
    );
    await tester.pump();
    await api.chunks.close();
    await tester.pumpAndSettle();

    final reply = container.read(chatControllerProvider).messages.last;
    expect(reply.fromUser, isFalse);
    expect(reply.model, 'Qwen/Qwen2.5-7B-Instruct');
    expect(find.text('Qwen/Qwen2.5-7B-Instruct'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test('上传中网络断开会退出忙碌并显示错误', () async {
    api.upload = (_) async => throw const SocketException('connection lost');
    await controller.send('分析', streaming: true, filePaths: ['/tmp/a.txt']);
    final state = container.read(chatControllerProvider);
    expect(api.body, isNull);
    expect(state.error, contains('connection lost'));
    expect(state.loading, false);
    expect(state.uploading, false);
    // The pre-flight upload failed, so the optimistic bubble is rolled back;
    // the composer restores the text and attachments for a clean resend.
    expect(state.messages, isEmpty);
    expect(state.errorCode, 'attachment_upload_failed');
    expect(state.retryable, isTrue);
  });

  testWidgets('上传中退出再进入会看到后台完成的回复', (tester) async {
    final upload = Completer<Map<String, dynamic>>();
    api.upload = (_) => upload.future;
    picker.result = FilePickerResult([
      PlatformFile(name: 'a.txt', path: '/tmp/a.txt', size: 10),
    ]);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.tap(find.byKey(const Key('chatAttachButton')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('chatPromptField')), '分析');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();
    expect(container.read(chatControllerProvider).uploading, true);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: Text('离开聊天'))),
      ),
    );
    await tester.pump();
    expect(find.text('离开聊天'), findsOneWidget);

    upload.complete({
      'id': 9,
      'filename': 'a.txt',
      'content_type': 'text/plain',
    });
    await tester.pump();
    api.chunks.add(utf8.encode('{"delta":"回答"}\n'));
    await api.chunks.close();
    await tester.pump();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.pump();
    expect(find.text('回答'), findsOneWidget);
    expect(find.text('分析'), findsOneWidget);
    // 附件卡片随用户消息进入气泡，发送后不再停留在输入框上方（A131）。
    expect(find.text('a.txt'), findsOneWidget);
  });

  testWidgets('选文件时拦截超限/不支持类型并去重同名附件', (tester) async {
    picker.result = FilePickerResult([
      PlatformFile(name: 'big.bin', path: '/tmp/big.bin', size: 10),
      PlatformFile(name: 'a.txt', path: '/tmp/a.txt', size: 10),
      PlatformFile(name: 'a.txt', path: '/tmp/a2.txt', size: 10),
      PlatformFile(
        name: 'huge.zip',
        path: '/tmp/huge.zip',
        size: attachmentMaxBytes + 1,
      ),
    ]);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.tap(find.byKey(const Key('chatAttachButton')));
    await tester.pumpAndSettle();

    // .bin 与超大 zip 不应进入附件区；同名同大小的 a.txt 只保留一个 chip。
    expect(find.text('big.bin'), findsNothing);
    expect(find.text('huge.zip'), findsNothing);
    expect(find.text('a.txt'), findsOneWidget);
    expect(find.textContaining('超过'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('服务端拒绝附件时回填文本但不恢复无效附件', (tester) async {
    api.upload = (_) async =>
        throw CloudAuthException('不支持的文件类型：.apk（HTTP 400）', statusCode: 400);
    picker.result = FilePickerResult([
      PlatformFile(name: 'a.txt', path: '/tmp/a.txt', size: 10),
    ]);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.tap(find.byKey(const Key('chatAttachButton')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('chatPromptField')), '分析');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pumpAndSettle();

    // Text returns for editing, but the rejected file is not re-attached.
    expect(
      tester
          .widget<TextField>(find.byKey(const Key('chatPromptField')))
          .controller
          ?.text,
      '分析',
    );
    expect(find.text('a.txt'), findsNothing);
    expect(find.textContaining('不支持的文件类型'), findsOneWidget);
    // The optimistic bubble was removed so a resend cannot duplicate it.
    expect(container.read(chatControllerProvider).messages, isEmpty);
  });

  testWidgets('上传网络失败时回填文本与附件以便原样重试', (tester) async {
    api.upload = (_) async => throw CloudAuthException('上传中断，请检查网络后重试');
    picker.result = FilePickerResult([
      PlatformFile(name: 'a.txt', path: '/tmp/a.txt', size: 10),
    ]);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.tap(find.byKey(const Key('chatAttachButton')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('chatPromptField')), '分析');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pumpAndSettle();

    expect(
      tester
          .widget<TextField>(find.byKey(const Key('chatPromptField')))
          .controller
          ?.text,
      '分析',
    );
    expect(find.text('a.txt'), findsOneWidget);
    expect(container.read(chatControllerProvider).messages, isEmpty);
  });

  testWidgets('发送中网络断开显示错误原文', (tester) async {
    api.throwOnStream = true;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('chatPromptField')), '问题');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('connection lost'), findsOneWidget);
    expect(find.text('问题'), findsWidgets);
    expect(find.text('正在接收回复…'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('模型服务缺失时聊天展示配置引导而非通用 500 文案', (tester) async {
    final container = ProviderContainer(
      overrides: [
        authenticatedClientProvider.overrideWithValue(
          _UnconfiguredApi(
            (_, __, ___) async => throw const SocketException('down'),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('chatPromptField')), '问题');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();
    await tester.pump();
    await tester.pump();

    expect(find.text('未配置模型服务'), findsOneWidget);
    expect(
      find.byKey(const Key('modelServiceConfigureButton')),
      findsOneWidget,
    );
    expect(find.textContaining('服务内部错误'), findsNothing);
    expect(find.text('问题'), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('发送中退出再进入仍显示错误', (tester) async {
    api.streamGate = Completer<Stream<List<int>>>();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('chatPromptField')), '问题');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();
    expect(find.text('正在接收回复…'), findsOneWidget);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: Text('离开聊天'))),
      ),
    );
    await tester.pump();
    api.streamGate!.completeError(const SocketException('connection lost'));
    await tester.pump();
    await tester.pump();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('connection lost'), findsOneWidget);
    expect(find.text('问题'), findsOneWidget);
    expect(find.text('正在接收回复…'), findsNothing);
  });

  testWidgets('取消提示离开再进入仍可见并在数秒后自动消失', (tester) async {
    api.streamGate = Completer<Stream<List<int>>>();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('chatPromptField')), '问题');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();
    expect(find.text('正在接收回复…'), findsOneWidget);
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();
    expect(find.text('已取消，未收到回复内容'), findsOneWidget);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: Text('离开聊天'))),
      ),
    );
    await tester.pump();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.pump();
    // 离开再回来时提示仍在有效期内，继续可见。
    expect(find.text('已取消，未收到回复内容'), findsOneWidget);
    // 4 秒自动收起，避免提示常驻。
    await tester.pump(const Duration(seconds: 4));
    expect(find.text('已取消，未收到回复内容'), findsNothing);
    expect(find.text('正在接收回复…'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('历史会话加载进行中无法再次触发并发请求', (tester) async {
    api.historyGate = Completer<Object?>();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.tap(find.byKey(const Key('chatHistoryButton')));
    await tester.pump();
    await tester.pump();
    // The sheet opens immediately and starts its own refresh.
    expect(api.historyCalls, 1);
    expect(find.text('正在加载历史会话…'), findsOneWidget);
    // The open sheet covers the history button, so it cannot start another
    // request while the first one is still in flight.
    expect(
      find.byKey(const Key('chatHistoryButton')).hitTestable(),
      findsNothing,
    );
    expect(api.historyCalls, 1);
    api.historyGate!.complete({
      'items': [
        {'conversation_id': 99, 'prompt': '历史标题'},
      ],
    });
    await tester.pumpAndSettle();
    expect(find.text('历史标题'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('生成进行中仍可打开历史会话面板', (tester) async {
    api.historyItems = [
      {'conversation_id': 99, 'prompt': '历史标题'},
    ];
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('chatPromptField')), '生成中');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();
    expect(container.read(chatControllerProvider).loading, isTrue);

    await tester.tap(find.byKey(const Key('chatHistoryButton')));
    await tester.pumpAndSettle();

    // The button is no longer disabled while a stream is running; the sheet
    // opens immediately and the in-flight generation keeps running underneath.
    expect(find.text('历史会话'), findsOneWidget);
    expect(find.text('历史标题'), findsOneWidget);
    expect(container.read(chatControllerProvider).loading, isTrue);
    Navigator.of(tester.element(find.text('历史会话'))).pop();
    await tester.pumpAndSettle();
    await api.chunks.close();
  });

  testWidgets('生成进行中新建会话会先确认，确认后停止生成并清空', (tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('chatPromptField')), '生成中');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();
    expect(container.read(chatControllerProvider).loading, isTrue);

    await tester.tap(find.byKey(const Key('newChatButton')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    // The confirm step protects the in-flight reply; nothing is cancelled yet.
    expect(find.byKey(const Key('newChatWhileGeneratingDialog')), findsOneWidget);
    expect(container.read(chatControllerProvider).loading, isTrue);

    await tester.tap(find.byKey(const Key('newChatStopAndCreateButton')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    final chat = container.read(chatControllerProvider);
    expect(chat.loading, isFalse);
    expect(chat.messages, isEmpty);
    expect(
      tester
          .widget<TextField>(find.byKey(const Key('chatPromptField')))
          .controller
          ?.text,
      isEmpty,
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('生成进行中新建会话选择继续生成时保持原生成', (tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('chatPromptField')), '生成中');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();

    await tester.tap(find.byKey(const Key('newChatButton')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byKey(const Key('newChatKeepGeneratingButton')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(container.read(chatControllerProvider).loading, isTrue);
    // Cancel the still-running stream so its idle timeout timer does not leak
    // into the next test.
    container.read(chatControllerProvider.notifier).cancel();
    await tester.pump();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('短回复助手气泡保持最小可读宽度', (tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('chatPromptField')), '数数');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();
    api.chunks.add(
      utf8.encode(
        '${jsonEncode({
          'choices': [
            {
              'delta': {'content': '1'},
            },
          ],
        })}\n',
      ),
    );
    await tester.pump();
    await api.chunks.close();
    await tester.pumpAndSettle();

    final card = tester.getSize(
      find.ancestor(of: find.text('1'), matching: find.byType(Card)).first,
    );
    expect(card.width, greaterThanOrEqualTo(220));
    expect(tester.takeException(), isNull);
  });

  testWidgets('历史会话加载网络断开会带上异常原文', (tester) async {
    api.throwOnHistory = true;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.tap(find.byKey(const Key('chatHistoryButton')));
    await tester.pumpAndSettle();
    expect(find.textContaining('connection lost'), findsOneWidget);
    expect(find.text('暂无历史会话'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('历史加载错误不会污染聊天错误区，重开历史仍可看到原文', (tester) async {
    api.historyGate = Completer<Object?>();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.tap(find.byKey(const Key('chatHistoryButton')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    // Close the sheet while its request is still pending.
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: Text('离开聊天'))),
      ),
    );
    await tester.pump();
    api.historyGate!.completeError(const SocketException('connection lost'));
    await tester.pump();
    await tester.pump();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.pump();
    // The chat page itself must not surface a history-list failure.
    expect(find.textContaining('connection lost'), findsNothing);
    await tester.tap(find.byKey(const Key('chatHistoryButton')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.textContaining('connection lost'), findsOneWidget);
    expect(find.text('暂无历史会话'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('重命名保存后列表立即显示新标题', (tester) async {
    api.historyItems = [
      {
        'conversation_id': 42,
        'title': '旧标题',
        'prompt': '旧标题',
        'created_at': '2026-11-20T03:41:00',
        'message_count': 2,
      },
    ];
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.tap(find.byKey(const Key('chatHistoryButton')));
    await tester.pumpAndSettle();
    expect(find.text('旧标题'), findsOneWidget);

    await tester.longPress(find.text('旧标题'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('重命名'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, '新标题');
    await tester.tap(find.text('保存'));
    // Only advance UI without waiting for another history request: the row must
    // already show the renamed title.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('新标题'), findsOneWidget);
    expect(find.text('旧标题'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('切账号后旧账号的历史弹层不会弹出', (tester) async {
    final auth = ModuleAuth(Fixture())..switchAccount('alice');
    final scoped = ProviderContainer(
      overrides: [
        authControllerProvider.overrideWith((_) => auth),
        authenticatedClientProvider.overrideWithValue(api),
      ],
    );
    addTearDown(scoped.dispose);
    api.historyGate = Completer<Object?>();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: scoped,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.tap(find.byKey(const Key('chatHistoryButton')));
    await tester.pump();

    auth.switchAccount('bob');
    await tester.pump();
    await tester.pump();

    api.historyGate!.complete({
      'items': [
        {'conversation_id': 1, 'prompt': '上一账号的会话'},
      ],
    });
    await tester.pumpAndSettle();

    expect(find.text('上一账号的会话'), findsNothing);
    expect(find.text('暂无历史会话'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('点击历史会话显示加载态并按 conversation_id 拉取详情', (tester) async {
    api.historyItems = [
      {'conversation_id': 99, 'prompt': '历史标题'},
    ];
    api.conversationGate = Completer<Object?>();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.tap(find.byKey(const Key('chatHistoryButton')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('历史标题'));
    await tester.pump();

    expect(find.text('正在加载历史会话…'), findsOneWidget);
    expect(api.endpoint, '/api/v1/conversation/history');
    expect(api.body!['conversation_id'], 99);

    api.conversationGate!.complete({
      'conversation_id': 99,
      'items': [
        {'prompt': '另一问题', 'response': '另一回答'},
      ],
    });
    await tester.pumpAndSettle();
    expect(find.text('另一问题'), findsOneWidget);
    expect(find.text('另一回答'), findsOneWidget);
    expect(find.text('正在加载历史会话…'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('删除会话成功后提示「会话已删除」且条目消失', (tester) async {
    final rows = <Map<String, dynamic>>[
      {
        'conversation_id': 11,
        'prompt': '待删除会话',
        'created_at': '2026-11-20T03:41:00',
        'message_count': 2,
      },
      {
        'conversation_id': 12,
        'prompt': '保留会话',
        'created_at': '2026-11-20T04:00:00',
        'message_count': 2,
      },
    ];
    final deletable = _DeletableHistoryApi(rows);
    final scoped = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(deletable)],
    );
    addTearDown(scoped.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: scoped,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.tap(find.byKey(const Key('chatHistoryButton')));
    await tester.pumpAndSettle();

    // 待删除会话在列表第一条，取该行的操作菜单。
    await tester.tap(find.byTooltip('会话操作').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(of: find.byType(AlertDialog), matching: find.text('删除')),
    );
    await tester.pumpAndSettle();

    expect(find.text('会话已删除'), findsOneWidget);
    expect(find.text('待删除会话'), findsNothing);
    expect(find.text('保留会话'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  Future<void> openAndDeleteFirst(
    WidgetTester tester,
    _DeletableHistoryApi api,
  ) async {
    final scoped = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(scoped.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: scoped,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.tap(find.byKey(const Key('chatHistoryButton')));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('会话操作').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(of: find.byType(AlertDialog), matching: find.text('删除')),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('删除返回 404 时按已删除处理并移除条目', (tester) async {
    final api = _DeletableHistoryApi([
      {
        'conversation_id': 11,
        'prompt': '已不存在的会话',
        'created_at': '2026-11-20T03:41:00',
        'message_count': 2,
      },
      {
        'conversation_id': 12,
        'prompt': '保留会话',
        'created_at': '2026-11-20T04:00:00',
        'message_count': 2,
      },
    ], deleteMode: 'notFound');
    await openAndDeleteFirst(tester, api);

    expect(find.text('会话已删除'), findsOneWidget);
    expect(find.text('已不存在的会话'), findsNothing);
    expect(find.textContaining('删除失败'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('删除超时但服务端已删时重新核对并按成功处理', (tester) async {
    final api = _DeletableHistoryApi([
      {
        'conversation_id': 11,
        'prompt': '超时已删会话',
        'created_at': '2026-11-20T03:41:00',
        'message_count': 2,
      },
      {
        'conversation_id': 12,
        'prompt': '保留会话',
        'created_at': '2026-11-20T04:00:00',
        'message_count': 2,
      },
    ], deleteMode: 'timeoutDeleted');
    await openAndDeleteFirst(tester, api);

    expect(find.text('会话已删除'), findsOneWidget);
    expect(find.text('超时已删会话'), findsNothing);
    expect(find.textContaining('删除失败'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('删除超时且服务端仍在时保留条目并提示失败', (tester) async {
    final api = _DeletableHistoryApi([
      {
        'conversation_id': 11,
        'prompt': '仍然存在的会话',
        'created_at': '2026-11-20T03:41:00',
        'message_count': 2,
      },
      {
        'conversation_id': 12,
        'prompt': '保留会话',
        'created_at': '2026-11-20T04:00:00',
        'message_count': 2,
      },
    ], deleteMode: 'timeoutStale');
    await openAndDeleteFirst(tester, api);

    expect(find.textContaining('删除失败'), findsOneWidget);
    expect(find.text('仍然存在的会话'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('深度推理开关暴露 checked 语义并在开启后可切换', (tester) async {
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );

    var node = tester.getSemantics(find.byKey(const Key('reasoningToggle')));
    expect(node.flagsCollection.toStrings(), contains('hasCheckedState'));
    expect(node.flagsCollection.isChecked, CheckedState.isFalse);
    await tester.tap(find.byKey(const Key('reasoningToggle')));
    await tester.pump();
    node = tester.getSemantics(find.byKey(const Key('reasoningToggle')));
    expect(node.flagsCollection.isChecked, CheckedState.isTrue);

    var search = tester.getSemantics(find.byKey(const Key('searchToggle')));
    expect(search.flagsCollection.isChecked, CheckedState.isFalse);
    await tester.tap(find.byKey(const Key('searchToggle')));
    await tester.pump();
    search = tester.getSemantics(find.byKey(const Key('searchToggle')));
    expect(search.flagsCollection.isChecked, CheckedState.isTrue);
    handle.dispose();
    expect(tester.takeException(), isNull);
  });

  testWidgets('深度推理增量会续期，停止输出 60 秒后给出超时提示', (tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.tap(find.byKey(const Key('reasoningToggle')));
    await tester.pump();
    await tester.enterText(
      find.byKey(const Key('chatPromptField')),
      'what is 2+2',
    );
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();
    api.chunks.add(
      utf8.encode('{"choices":[{"delta":{"reasoning_content":"先分析问题"}}]}\n'),
    );
    await tester.pump();

    expect(find.text('深度推理中，模型正在思考…'), findsOneWidget);
    // 推理增量是真实进度，会重置空闲计时，不能被误判为中断。
    await tester.pump(const Duration(seconds: 50));
    expect(find.text('等待回复超时，请稍后重试'), findsNothing);
    api.chunks.add(
      utf8.encode('{"choices":[{"delta":{"reasoning_content":"继续分析"}}]}\n'),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 59));
    expect(find.text('等待回复超时，请稍后重试'), findsNothing);
    // 距最后一次推理增量满 60 秒仍无新数据，判定流已中断。
    await tester.pump(const Duration(seconds: 2));
    expect(find.text('等待回复超时，请稍后重试'), findsOneWidget);
    expect(find.text('深度推理中，模型正在思考…'), findsNothing);

    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();
    // 取消提示 4 秒后自动收起，推进定时器避免遗留 pending timer。
    await tester.pump(const Duration(seconds: 4));
    expect(tester.takeException(), isNull);
  });

  testWidgets('纯空白推理增量不会生成空白助手气泡', (tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.tap(find.byKey(const Key('reasoningToggle')));
    await tester.pump();
    await tester.enterText(find.byKey(const Key('chatPromptField')), '问题');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();
    expect(find.byKey(const Key('chatPendingBubble')), findsOneWidget);

    // 只有空白推理增量时不能插入助手消息，否则会出现一个空 Card 圆圈气泡；
    // 等待气泡应继续显示，直到出现真实内容。
    api.chunks.add(
      utf8.encode('{"choices":[{"delta":{"reasoning_content":"   "}}]}\n'),
    );
    await tester.pump();
    expect(find.byKey(const Key('chatPendingBubble')), findsOneWidget);
    expect(find.text('正在思考...'), findsNothing);

    api.chunks.add(
      utf8.encode('{"choices":[{"delta":{"reasoning_content":"真正思考"}}]}\n'),
    );
    await tester.pump();
    expect(find.text('正在思考...'), findsOneWidget);

    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();
    await tester.pump(const Duration(seconds: 4));
    expect(tester.takeException(), isNull);
  });

  testWidgets('连续两轮聊天第二轮继续渲染回复并复用会话 ID', (tester) async {
    final api = SequentialChatApi();
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );

    api.turns.add(['{"conversation_id":42}\n{"delta":"第一轮回复"}\n']);
    await tester.enterText(find.byKey(const Key('chatPromptField')), 'say hi');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();
    await tester.pump();
    expect(find.text('第一轮回复'), findsOneWidget);
    expect(container.read(chatControllerProvider).conversationId, 42);

    api.turns.add(['{"conversation_id":42}\n{"delta":"第二轮回复"}\n']);
    await tester.enterText(
      find.byKey(const Key('chatPromptField')),
      'What question did I ask you in my first message',
    );
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();
    await tester.pump();

    expect(api.requests, hasLength(2));
    expect(api.requests.last['conversation_id'], 42);
    expect(find.text('第二轮回复'), findsOneWidget);
    expect(find.text('第一轮回复'), findsOneWidget);
    expect(find.byKey(const Key('chatPendingBubble')), findsNothing);
    expect(container.read(chatControllerProvider).loading, isFalse);
    expect(tester.takeException(), isNull);
  });

  test('令牌轮换不清空会话且下一轮复用 conversation_id', () async {
    final auth = RotatingAuth(Fixture())..switchAccount('alice');
    final api = SequentialChatApi();
    final container = ProviderContainer(
      overrides: [
        authControllerProvider.overrideWith((_) => auth),
        authenticatedClientProvider.overrideWithValue(api),
      ],
    );
    addTearDown(container.dispose);
    final subscription = container.listen(chatControllerProvider, (_, __) {});
    addTearDown(subscription.close);
    final controller = container.read(chatControllerProvider.notifier);

    api.turns.add(['{"conversation_id":42}\n{"delta":"第一轮回复"}\n']);
    await controller.send('say hi', streaming: true);
    expect(container.read(chatControllerProvider).conversationId, 42);
    expect(container.read(chatControllerProvider).messages, hasLength(2));

    auth.rotateToken();
    await Future<void>.delayed(Duration.zero);
    expect(container.read(chatControllerProvider).conversationId, 42);
    expect(container.read(chatControllerProvider).messages, hasLength(2));

    api.turns.add(['{"conversation_id":42}\n{"delta":"第二轮回复"}\n']);
    await controller.send('second turn', streaming: true);
    expect(api.requests.last['conversation_id'], 42);
    final messages = container.read(chatControllerProvider).messages;
    expect(messages.last.text, '第二轮回复');
  });

  testWidgets('切换账号仍会清空草稿', (tester) async {
    final auth = RotatingAuth(Fixture())..switchAccount('alice');
    final container = ProviderContainer(
      overrides: [
        authControllerProvider.overrideWith((_) => auth),
        authenticatedClientProvider.overrideWithValue(SequentialChatApi()),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('chatPromptField')), 'draft');

    auth.rotateToken();
    await tester.pump();
    expect(
      tester
          .widget<TextField>(find.byKey(const Key('chatPromptField')))
          .controller!
          .text,
      'draft',
    );

    auth.switchAccount('bob');
    await tester.pump();
    expect(
      tester
          .widget<TextField>(find.byKey(const Key('chatPromptField')))
          .controller!
          .text,
      isEmpty,
    );
  });

  testWidgets('页面被令牌过期销毁后重建会恢复未发送草稿', (tester) async {
    final auth = ModuleAuth(Fixture())..switchAccount('alice');
    final scoped = ProviderContainer(
      overrides: [
        authControllerProvider.overrideWith((_) => auth),
        authenticatedClientProvider.overrideWithValue(SequentialChatApi()),
      ],
    );
    addTearDown(scoped.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: scoped,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('chatPromptField')), '过期前的草稿');

    // A token expiry replaces the shell with the login page, destroying
    // ChatPage; signing back into the same account builds a fresh one.
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: scoped,
        child: const MaterialApp(home: Scaffold(body: Text('登录页'))),
      ),
    );
    await tester.pump();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: scoped,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.pump();

    expect(
      tester
          .widget<TextField>(find.byKey(const Key('chatPromptField')))
          .controller!
          .text,
      '过期前的草稿',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('取消后立即恢复发送态并可继续发送', (tester) async {
    final api = ChatApi()..streamGate = Completer<Stream<List<int>>>();
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('chatPromptField')), '第一轮');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();
    expect(find.byIcon(Icons.stop), findsOneWidget);

    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();
    expect(find.text('已取消，未收到回复内容'), findsOneWidget);
    expect(find.byIcon(Icons.send), findsOneWidget);
    expect(find.byKey(const Key('chatPendingBubble')), findsNothing);

    api.streamGate = null;
    await tester.enterText(find.byKey(const Key('chatPromptField')), '第二轮');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();
    api.chunks.add(utf8.encode('{"delta":"第二轮回复"}\n'));
    await tester.pump();
    expect(find.text('第二轮回复'), findsOneWidget);
    expect(find.byKey(const Key('chatPendingBubble')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('未收到任何内容时取消提示为未收到回复内容', (tester) async {
    final api = ChatApi()..streamGate = Completer<Stream<List<int>>>();
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('chatPromptField')), '还没回复');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();

    expect(find.text('已取消，未收到回复内容'), findsOneWidget);
    expect(find.text('已取消，已接收的内容已保留'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('上传中取消在界面提示附件未上传完成并标记附件', (tester) async {
    final api = ChatApi();
    final upload = Completer<Map<String, dynamic>>();
    api.upload = (_) => upload.future;
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);
    picker.result = FilePickerResult([
      PlatformFile(name: 'a.txt', path: '/tmp/a.txt', size: 10),
    ]);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.tap(find.byKey(const Key('chatAttachButton')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('chatPromptField')), '分析附件');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();
    expect(find.textContaining('正在上传附件'), findsOneWidget);

    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();

    expect(find.text('已取消，附件未上传完成'), findsOneWidget);
    expect(find.text('已取消，已接收的内容已保留'), findsNothing);
    expect(find.text('a.txt（未上传完成）'), findsOneWidget);
    upload.complete({'filename': 'a.txt'});
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('新增消息后聊天列表自动滚动到底部', (tester) async {
    final api = SequentialChatApi();
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    final longReply = List.generate(80, (i) => '第 $i 行').join('\n');
    api.turns.add(['{"conversation_id":42}\n{"delta":"$longReply"}\n']);
    await tester.enterText(find.byKey(const Key('chatPromptField')), '第一轮');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pumpAndSettle();
    expect(container.read(chatControllerProvider).messages, hasLength(2));

    api.turns.add(['{"conversation_id":42}\n{"delta":"第二轮回复"}\n']);
    await tester.enterText(find.byKey(const Key('chatPromptField')), '第二轮');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pumpAndSettle();
    expect(container.read(chatControllerProvider).messages, hasLength(4));

    expect(find.text('第二轮回复'), findsOneWidget);
    final list = tester.widget<ListView>(
      find.byKey(const Key('chatMessageList')),
    );
    expect(
      list.controller!.position.pixels,
      closeTo(list.controller!.position.maxScrollExtent, 1),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('第二轮长回复新增内容超过阈值后仍自动滚动到底部', (tester) async {
    final api = SequentialChatApi();
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    final firstReply = List.generate(60, (i) => '第一轮第 $i 行').join('\n');
    api.turns.add(['{"conversation_id":42}\n{"delta":"$firstReply"}\n']);
    await tester.enterText(find.byKey(const Key('chatPromptField')), '第一轮');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pumpAndSettle();

    final secondReply = List.generate(60, (i) => '第二轮第 $i 行').join('\n');
    api.turns.add(['{"conversation_id":42}\n{"delta":"$secondReply"}\n']);
    await tester.enterText(find.byKey(const Key('chatPromptField')), '第二轮');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pumpAndSettle();

    final list = tester.widget<ListView>(
      find.byKey(const Key('chatMessageList')),
    );
    expect(
      list.controller!.position.pixels,
      closeTo(list.controller!.position.maxScrollExtent, 1),
    );
    expect(find.textContaining('第二轮第 59 行'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('少于三条消息时列表收缩并贴近底部', (tester) async {
    final api = SequentialChatApi();
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    api.turns.add(['{"conversation_id":42}\n{"delta":"简短回复"}\n']);
    await tester.enterText(find.byKey(const Key('chatPromptField')), '第一轮');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pumpAndSettle();

    final list = tester.widget<ListView>(
      find.byKey(const Key('chatMessageList')),
    );
    expect(list.shrinkWrap, isTrue);
    final align = tester.widget<Align>(
      find.ancestor(
        of: find.byKey(const Key('chatMessageList')),
        matching: find.byType(Align),
      ).first,
    );
    expect(align.alignment, Alignment.bottomCenter);
    expect(tester.takeException(), isNull);
  });

  testWidgets('流式期间用户上滑接管滚动，后续增量不再把列表拽回底部', (tester) async {
    // 打开一个未结束的流，模拟回复还在持续输出。
    final stream = StreamController<List<int>>();
    final gated = _GatedChatApi(stream);
    final gatedContainer = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(gated)],
    );
    addTearDown(gatedContainer.dispose);
    addTearDown(stream.close);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: gatedContainer,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    final longReply = List.generate(80, (i) => '流式第 $i 行').join('\n');
    stream.add(utf8.encode('{"conversation_id":7}\n{"delta":"$longReply"}\n'));
    await tester.enterText(find.byKey(const Key('chatPromptField')), '流式提问');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pumpAndSettle();

    final list = tester.widget<ListView>(
      find.byKey(const Key('chatMessageList')),
    );
    final controller = list.controller!;
    expect(
      controller.position.pixels,
      closeTo(controller.position.maxScrollExtent, 1),
    );

    // 按住并小幅向下拖动（查看上文）的过程中持续注入单行增量：旧逻辑每次状态刷新都会在
    // post-frame 里 jumpTo 底部，而此时距底部仍不到 80px，于是每个增量都
    // goIdle() 取消正在进行的拖动，列表被按住不放却怎么滑都滑不动。
    final before = controller.position.pixels;
    final gesture = await tester.startGesture(
      tester.getCenter(find.byKey(const Key('chatMessageList'))),
    );
    await gesture.moveBy(const Offset(0, 40));
    await tester.pump();
    stream.add(utf8.encode('{"delta":"\\n流式追加第 1 行"}\n'));
    await tester.pump();
    await gesture.moveBy(const Offset(0, 40));
    await tester.pump();
    stream.add(utf8.encode('{"delta":"\\n流式追加第 2 行"}\n'));
    await tester.pump();
    await gesture.moveBy(const Offset(0, 40));
    await tester.pump();
    stream.add(utf8.encode('{"delta":"\\n流式追加第 3 行"}\n'));
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();

    expect(
      controller.position.pixels,
      lessThan(before - 50),
      reason: '手指向下拖动查看上文时应真正滚动，不被流式增量拽回底部',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('首次发送等待 Provider 配置期间不闪回空态引导', (tester) async {
    final api = _GatedProviderApi();
    final gatedContainer = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(gatedContainer.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: gatedContainer,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.pump();
    expect(find.byKey(const Key('chatEmptyState')), findsOneWidget);

    api.turns.add(['{"conversation_id":42}\n{"delta":"回复"}\n']);
    await tester.enterText(find.byKey(const Key('chatPromptField')), '第一轮');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    // Provider 列表尚未返回：此时既不能显示空态引导，也要有等待反馈。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byKey(const Key('chatEmptyState')), findsNothing);
    expect(find.byKey(const Key('chatPendingBubble')), findsOneWidget);
    // 弱网下 Provider 配置解析可能耗时十几秒，用户气泡必须已经出现，不能
    // 让用户以为消息没有发出去。
    expect(find.text('第一轮'), findsOneWidget);

    api.providerGate.complete();
    await tester.pumpAndSettle();
    expect(find.text('回复'), findsOneWidget);
    expect(find.byKey(const Key('chatEmptyState')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('等待首包时显示可见的助手等待气泡', (tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('chatPromptField')), '你好');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();

    expect(find.byKey(const Key('chatPendingBubble')), findsOneWidget);
    expect(find.text('正在接收回复…'), findsOneWidget);

    api.chunks.add(utf8.encode('{"delta":"回答"}\n'));
    await tester.pump();
    expect(find.byKey(const Key('chatPendingBubble')), findsNothing);
    expect(find.text('回答'), findsOneWidget);

    await api.chunks.close();
    await tester.pump();
  });

  testWidgets('阶段事件不会无限重置等待超时', (tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('chatPromptField')), '你好');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();
    await tester.pump(const Duration(seconds: 50));

    api.chunks.add(utf8.encode('{"stage":"answering","status":"started"}\n'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 11));

    expect(find.text('等待回复超时，请稍后重试'), findsOneWidget);
    expect(find.byKey(const Key('chatPendingBubble')), findsNothing);
  });

  testWidgets('流式回复 60 秒无数据时给出超时提示', (tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('chatPromptField')), '你好');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();
    await tester.pump(const Duration(seconds: 61));

    expect(find.text('等待回复超时，请稍后重试'), findsOneWidget);
  });

  testWidgets('已输出内容后断流 60 秒仍判定中断并提供重试', (tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('chatPromptField')), '你好');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();
    api.chunks.add(utf8.encode('{"delta":"已经输出一半"}\n'));
    await tester.pump();
    expect(find.text('已经输出一半'), findsOneWidget);

    // 模拟网络中断：流保持打开但不再有任何数据。
    await tester.pump(const Duration(seconds: 61));
    expect(find.text('等待回复超时，请稍后重试'), findsOneWidget);
    expect(find.text('已经输出一半'), findsOneWidget);
    expect(find.byKey(const Key('chatRetryButton')), findsOneWidget);
    expect(find.byKey(const Key('chatPendingBubble')), findsNothing);
  });

  testWidgets('横屏短高度下空态引导仍然渲染且不溢出', (tester) async {
    tester.view.physicalSize = const Size(1600, 900);
    tester.view.devicePixelRatio = 2.88;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      MediaQuery.sizeOf(tester.element(find.byType(ChatPage))).height,
      lessThan(480),
    );
    expect(find.byKey(const Key('chatEmptyState')), findsOneWidget);
    expect(find.text('开始新的对话'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('横屏历史面板标题不被状态栏遮挡', (tester) async {
    tester.view.physicalSize = const Size(1600, 900);
    tester.view.devicePixelRatio = 2.88;
    // FakeViewPadding uses physical pixels; 69 / 2.88 is a 24dp status bar.
    tester.view.padding = const FakeViewPadding(top: 69);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPadding);
    api.historyItems = [
      {'conversation_id': 99, 'prompt': '历史标题'},
    ];

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('chatHistoryButton')));
    await tester.pumpAndSettle();

    final title = tester.getTopLeft(find.text('历史会话'));
    expect(title.dy, greaterThanOrEqualTo(24));
    expect(find.text('历史标题'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('选择模型后重启仍保留选择', (tester) async {
    final store = MemoryChatModelStore();
    ProviderContainer build() => ProviderContainer(
      overrides: [
        authControllerProvider.overrideWith(
          (_) => ModuleAuth(Fixture())..switchAccount('alice'),
        ),
        authenticatedClientProvider.overrideWithValue(api),
        chatModelStoreProvider.overrideWithValue(store),
      ],
    );
    var scoped = build();
    addTearDown(() => scoped.dispose());

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: scoped,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('chatModelField')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('chatModelOption_qwen2.5-7b')));
    await tester.pumpAndSettle();
    expect(store.preference?.key, 'Qwen/Qwen2.5-7B-Instruct');

    // A new container simulates a real process restart: only the store
    // survives, all in-memory provider state is gone.
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: scoped,
        child: const MaterialApp(home: Scaffold(body: Text('重启中'))),
      ),
    );
    await tester.pump();
    scoped.dispose();
    scoped = build();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: scoped,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      tester.widget<Text>(find.byKey(const Key('chatModelLabel'))).data,
      'Qwen2.5 7B',
    );
  });

  testWidgets('联网搜索开关重启后保留，切换账号按账号隔离', (tester) async {
    final store = MemoryChatSearchStore();
    final auth = ModuleAuth(Fixture())..switchAccount('alice');
    final scoped = ProviderContainer(
      overrides: [
        authControllerProvider.overrideWith((_) => auth),
        authenticatedClientProvider.overrideWithValue(api),
        chatSearchStoreProvider.overrideWithValue(store),
      ],
    );
    addTearDown(scoped.dispose);

    Future<void> pumpChat() async {
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: scoped,
          child: const MaterialApp(home: ChatPage()),
        ),
      );
      await tester.pumpAndSettle();
    }

    await pumpChat();
    await tester.tap(find.byKey(const Key('searchToggle')));
    await tester.pump();
    expect(store.values.values.single, isTrue);

    // Restart with the same account restores the persisted switch.
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: scoped,
        child: const MaterialApp(home: Scaffold(body: Text('重启中'))),
      ),
    );
    await tester.pump();
    await pumpChat();
    final search = tester.widget<FilterChip>(
      find.widgetWithText(FilterChip, '联网搜索'),
    );
    expect(search.selected, isTrue);

    // A different account starts from its own (unset) value.
    auth.switchAccount('bob');
    await tester.pumpAndSettle();
    final bobSearch = tester.widget<FilterChip>(
      find.widgetWithText(FilterChip, '联网搜索'),
    );
    expect(bobSearch.selected, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('长按助手消息显示中文操作而不是英文 Select all', (tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('chatPromptField')), '问题');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();
    api.chunks.add(utf8.encode('{"delta":"回答内容"}\n{"conversation_id":42}\n'));
    await tester.pumpAndSettle();

    await tester.longPress(find.text('回答内容'));
    await tester.pumpAndSettle();

    expect(find.text('复制全文'), findsOneWidget);
    expect(find.text('重新生成'), findsOneWidget);
    expect(find.text('引用'), findsOneWidget);
    expect(find.text('全选'), findsOneWidget);
    expect(find.text('Select all'), findsNothing);
    // Android 菜单用显式不透明表面，避免首帧只剩阴影、背景短暂透明。
    expect(
      find.byKey(const Key('assistantContextMenuSurface')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('引用助手消息会带引用前缀填入输入框', (tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ChatPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('chatPromptField')), '问题');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pump();
    api.chunks.add(utf8.encode('{"delta":"回答内容"}\n{"conversation_id":42}\n'));
    await tester.pumpAndSettle();

    await tester.longPress(find.text('回答内容'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('引用'));
    await tester.pumpAndSettle();

    final field = tester.widget<TextField>(
      find.byKey(const Key('chatPromptField')),
    );
    expect(field.controller?.text, '> 回答内容\n\n');
    expect(field.focusNode?.hasFocus, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('重新生成会保留提问并重新请求随后替换旧回答', (tester) async {
    final api = SequentialChatApi();
    final scoped = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(scoped.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: scoped,
        child: const MaterialApp(home: ChatPage()),
      ),
    );

    api.turns.add(['{"conversation_id":42}\n{"delta":"旧回答"}\n']);
    await tester.enterText(find.byKey(const Key('chatPromptField')), '问题');
    await tester.tap(find.byKey(const Key('chatSendButton')));
    await tester.pumpAndSettle();
    expect(find.text('旧回答'), findsOneWidget);

    api.turns.add(['{"conversation_id":42}\n{"delta":"新回答"}\n']);
    await tester.longPress(find.text('旧回答'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('重新生成'));
    await tester.pumpAndSettle();

    expect(find.text('问题'), findsOneWidget);
    expect(find.text('新回答'), findsOneWidget);
    expect(find.text('旧回答'), findsNothing);
    expect(api.requests, hasLength(2));
    expect(api.requests.last['prompt'], '问题');
    expect(tester.takeException(), isNull);
  });
}
