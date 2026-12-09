import 'dart:async';
import 'dart:io';

import 'package:codingmatrix_desktop/application/auth_controller.dart';
import 'package:codingmatrix_desktop/application/active_capability.dart';
import 'package:codingmatrix_desktop/infrastructure/export/downloads_saver.dart';
import 'package:codingmatrix_desktop/infrastructure/share/file_sharer.dart';
import 'package:codingmatrix_desktop/presentation/file_center_page.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'agent_delivery_test.dart' show DeliveryApi;
import 'auth_session_test.dart' show Fixture;
import 'module_lifecycle_test.dart' show ModuleAuth;

class ChunkApi extends DeliveryApi {
  ChunkApi(super.handle);

  final uploaded = <int>[];
  int? failIndex;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    if (!path.contains('/upload/chunk/')) {
      return super.send(request);
    }
    final index = int.parse(path.split('/').last);
    if (failIndex == index) {
      throw const SocketException('connection lost');
    }
    uploaded.add(index);
    return http.StreamedResponse(const Stream<List<int>>.empty(), 200);
  }
}

Future<File> sampleFile() async {
  final file = File('${Directory.systemTemp.path}/cm_upload_resume.bin');
  await file.writeAsBytes(const [1, 2, 3, 4, 5, 6, 7, 8], flush: true);
  return file;
}

Map<String, dynamic> initResponse({List<int> uploadedChunks = const []}) => {
  'file_id': 'f1',
  'status': 'new',
  'chunk_size': 4,
  'total_chunks': 2,
  'uploaded_chunks': uploadedChunks,
};

Map<String, dynamic> mergeResponse() => {
  'success': true,
  'message': '分片合并成功',
  'file': {
    'id': 3,
    'filename': 'cm_upload_resume.bin',
    'file_size': 8,
    'content_type': 'application/octet-stream',
    'created_at': '2026-01-01T00:00:00',
    'download_url': '/api/v1/files/3/download',
  },
};

class FileApi extends DeliveryApi {
  FileApi() : super((_, _, _) async => null);

  Future<Map<String, dynamic>> Function(String)? upload;

  List<Map<String, dynamic>> initialFiles = const [];
  final filesByAccount = <String, List<Map<String, dynamic>>>{};
  String? currentAccount;
  int listCalls = 0;
  Future<List<Map<String, dynamic>>> Function()? listOverride;

  @override
  Future<List<Map<String, dynamic>>> listFiles({
    int page = 1,
    int pageSize = 50,
    int? conversationId,
  }) async {
    listCalls++;
    final override = listOverride;
    if (override != null) return override();
    final account = currentAccount;
    if (account != null && filesByAccount.containsKey(account)) {
      return filesByAccount[account]!;
    }
    return initialFiles;
  }

  @override
  Future<Map<String, dynamic>> uploadFile(
    String path, {
    void Function(int sent, int total)? onProgress,
  }) async {
    onProgress?.call(10, 10);
    return upload == null
        ? {
            'id': 1,
            'filename': 'a.txt',
            'file_size': 10,
            'content_type': 'text/plain',
            'created_at': '2026-01-01T00:00:00',
            'download_url': '/api/v1/files/1/download',
          }
        : await upload!(path);
  }

  Future<http.StreamedResponse> Function(http.BaseRequest)? downloadSend;

  final deleteCalls = <int>[];

  @override
  Future<void> deleteFile(int id) async {
    deleteCalls.add(id);
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (downloadSend != null) return downloadSend!(request);
    return super.send(request);
  }
}

class TestPicker extends FilePicker {
  FilePickerResult? result;
  Object? error;
  Completer<FilePickerResult?>? pending;
  int picks = 0;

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
    if (error != null) throw error!;
    expect(allowMultiple, true);
    picks++;
    return pending?.future ?? result;
  }
}

class FakeDownloadsSaver extends DownloadsSaver {
  FakeDownloadsSaver({this.saved, this.failure});

  final String? saved;
  final Object? failure;

  @override
  bool get isSupported => true;

  @override
  Future<DownloadsSaveResult?> save(
    String sourcePath, {
    required String fileName,
    required String mimeType,
  }) async {
    if (failure != null) throw failure!;
    final result = saved;
    if (result == null) return null;
    return DownloadsSaveResult(
      path: result,
      fileName: result.split(RegExp(r'[\\/]')).last,
    );
  }
}

void main() {
  test('断点续传跳过已上传分片并合并', () async {
    final file = await sampleFile();
    final api = ChunkApi((path, method, body) async {
      expect(method, 'POST');
      if (path.startsWith('/api/v1/files/upload/init')) {
        return initResponse(uploadedChunks: const [0]);
      }
      if (path.startsWith('/api/v1/files/upload/merge/f1')) {
        return mergeResponse();
      }
      fail('unexpected $path');
    });

    final result = await api.uploadFileResumable(file.path);
    expect(api.uploaded, [1]);
    // The merge endpoint wraps the record in `file`; callers must still get the
    // flat FileUploadResponse shape (filename/download_url/id).
    expect(result['filename'], 'cm_upload_resume.bin');
    expect(result['download_url'], '/api/v1/files/3/download');
    expect(result['id'], 3);
  });

  test('秒传命中时展开 existing_file 返回扁平文件记录', () async {
    final file = await sampleFile();
    final api = ChunkApi((path, method, body) async {
      expect(path.startsWith('/api/v1/files/upload/init'), true);
      return {
        'file_id': '9',
        'status': 'exists',
        'message': '文件已存在，支持秒传',
        'existing_file': {
          'id': 9,
          'filename': 'cm_upload_resume.bin',
          'file_size': 8,
          'content_type': 'application/octet-stream',
          'created_at': '2026-01-01T00:00:00',
          'download_url': '/api/v1/files/9/download',
        },
      };
    });

    final result = await api.uploadFileResumable(file.path);
    expect(api.uploaded, isEmpty);
    expect(result['id'], 9);
    expect(result['filename'], 'cm_upload_resume.bin');
  });

  test('分片上传网络断开后再次上传从已上传分片续传', () async {
    final file = await sampleFile();
    var attempt = 0;
    final api = ChunkApi((path, method, body) async {
      if (path.startsWith('/api/v1/files/upload/init')) {
        return initResponse(
          uploadedChunks: attempt == 0 ? const [] : const [0],
        );
      }
      if (path.startsWith('/api/v1/files/upload/merge/f1')) {
        return mergeResponse();
      }
      fail('unexpected $path');
    });

    api.failIndex = 1;
    await expectLater(
      api.uploadFileResumable(file.path),
      throwsA(
        isA<SocketException>().having(
          (error) => error.message,
          'message',
          'connection lost',
        ),
      ),
    );
    expect(api.uploaded, [0]);

    attempt = 1;
    api.failIndex = null;
    final result = await api.uploadFileResumable(file.path);
    expect(api.uploaded, [0, 1]);
    expect(result['filename'], 'cm_upload_resume.bin');
  });

  testWidgets('选择文件进行中无法再次打开选择器', (tester) async {
    final picker = TestPicker()..pending = Completer<FilePickerResult?>();
    FilePicker.platform = picker;
    final api = FileApi();
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: FileCenterPage()),
      ),
    );
    await tester.tap(find.text('选择文件上传'));
    await tester.pump();
    expect(picker.picks, 1);
    await tester.tap(find.byIcon(Icons.upload_file), warnIfMissed: false);
    await tester.pump();
    expect(picker.picks, 1);
    picker.pending!.complete(null);
    await tester.pump();
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('未上传文件时给出空状态提示', (tester) async {
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(FileApi())],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: FileCenterPage()),
      ),
    );
    await tester.pump();
    expect(find.text('尚未上传文件'), findsOneWidget);
  });

  testWidgets('文件列表展示文件名、大小和时间，不暴露后端路径', (tester) async {
    FilePicker.platform = TestPicker()
      ..result = FilePickerResult([
        PlatformFile(name: 'a.txt', path: '/tmp/a.txt', size: 10),
      ]);
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(FileApi())],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: FileCenterPage()),
      ),
    );
    await tester.tap(find.text('选择文件上传'));
    await tester.pump();
    await tester.pump();

    expect(find.text('a.txt'), findsOneWidget);
    expect(find.textContaining('10 B · 2026-01-01'), findsOneWidget);
    expect(find.textContaining('/api/v1/files'), findsNothing);
    expect(find.text('下载'), findsOneWidget);
  });

  testWidgets('稀疏嵌套响应不会把 ID 或下载地址当文件名', (tester) async {
    FilePicker.platform = TestPicker()
      ..result = FilePickerResult([
        PlatformFile(name: 'a.txt', path: '/tmp/a.txt', size: 10),
      ]);
    final api = FileApi()
      ..upload = (_) async => {
        'file': {
          'id': 1,
          'filename': 1,
          'created_at': '/api/v1/files/1',
          'download_url': '/api/v1/files/1/download',
        },
      };
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: FileCenterPage()),
      ),
    );
    await tester.tap(find.text('选择文件上传'));
    await tester.pump();
    await tester.pump();

    expect(find.text('a.txt'), findsOneWidget);
    expect(find.textContaining('10 B'), findsOneWidget);
    expect(find.textContaining('时间未知'), findsOneWidget);
    expect(find.text('1'), findsNothing);
    expect(find.textContaining('/api/v1/files'), findsNothing);
    expect(find.text('下载'), findsOneWidget);
  });

  testWidgets('上传完成提示自动消失', (tester) async {
    FilePicker.platform = TestPicker()
      ..result = FilePickerResult([
        PlatformFile(name: 'a.txt', path: '/tmp/a.txt', size: 10),
      ]);
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(FileApi())],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: FileCenterPage()),
      ),
    );
    await tester.tap(find.text('选择文件上传'));
    await tester.pump();
    await tester.pump();
    expect(find.text('上传完成'), findsOneWidget);

    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(find.text('上传完成'), findsNothing);
  });

  testWidgets('进入页面拉取账号历史文件，切换账号后只显示新账号文件', (tester) async {
    final auth = ModuleAuth(Fixture())..switchAccount('alice');
    final api = FileApi()
      ..currentAccount = 'alice'
      ..filesByAccount['alice'] = [
        {
          'id': 7,
          'filename': 'upl55.txt',
          'file_size': 55,
          'content_type': 'text/plain',
          'created_at': '2026-12-01T00:00:00',
          'download_url': '/api/v1/files/7/download',
        },
      ]
      ..filesByAccount['bob'] = [
        {
          'id': 9,
          'filename': 'bob-only.md',
          'file_size': 12,
          'content_type': 'text/markdown',
          'created_at': '2026-12-02T00:00:00',
          'download_url': '/api/v1/files/9/download',
        },
      ];
    final container = ProviderContainer(
      overrides: [
        authControllerProvider.overrideWith((_) => auth),
        authenticatedClientProvider.overrideWithValue(api),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: FileCenterPage()),
      ),
    );
    await tester.pumpAndSettle();
    // 重登/换设备后应看到服务端该账号的历史文件，而不是空列表。
    expect(find.text('upl55.txt'), findsOneWidget);

    api.currentAccount = 'bob';
    auth.switchAccount('bob');
    await tester.pumpAndSettle();
    expect(find.text('upl55.txt'), findsNothing);
    expect(find.text('bob-only.md'), findsOneWidget);
  });

  testWidgets('切换账号清空文件列表和提示', (tester) async {
    final auth = ModuleAuth(Fixture())..switchAccount('alice');
    final picker = TestPicker()
      ..result = FilePickerResult([
        PlatformFile(name: 'a.txt', path: '/tmp/a.txt', size: 10),
      ]);
    FilePicker.platform = picker;
    final container = ProviderContainer(
      overrides: [
        authControllerProvider.overrideWith((_) => auth),
        authenticatedClientProvider.overrideWithValue(FileApi()),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: FileCenterPage()),
      ),
    );
    await tester.tap(find.text('选择文件上传'));
    await tester.pump();
    await tester.pump();
    expect(find.text('a.txt'), findsOneWidget);
    expect(find.text('上传完成'), findsOneWidget);

    auth.switchAccount('bob');
    await tester.pumpAndSettle();

    expect(find.text('a.txt'), findsNothing);
    expect(find.text('上传完成'), findsNothing);
  });

  testWidgets('切换账号后旧账号的上传结果不会写入新列表', (tester) async {
    final auth = ModuleAuth(Fixture())..switchAccount('alice');
    final picker = TestPicker()
      ..result = FilePickerResult([
        PlatformFile(name: 'a.txt', path: '/tmp/a.txt', size: 10),
      ]);
    FilePicker.platform = picker;
    final pending = Completer<Map<String, dynamic>>();
    final api = FileApi()..upload = (_) => pending.future;
    final container = ProviderContainer(
      overrides: [
        authControllerProvider.overrideWith((_) => auth),
        authenticatedClientProvider.overrideWithValue(api),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: FileCenterPage()),
      ),
    );
    await tester.tap(find.text('选择文件上传'));
    await tester.pump();
    await tester.pump();
    expect(find.text('上传中...'), findsOneWidget);

    auth.switchAccount('bob');
    await tester.pump();
    await tester.pump();
    expect(find.text('a.txt'), findsNothing);

    pending.complete({
      'id': 1,
      'filename': 'a.txt',
      'file_size': 10,
      'content_type': 'text/plain',
      'created_at': '2026-01-01T00:00:00',
      'download_url': '/api/v1/files/1/download',
    });
    await tester.pump();
    await tester.pump();

    expect(find.text('a.txt'), findsNothing);
    expect(find.text('上传完成'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('文件中心上传中网络断开显示失败', (tester) async {
    final picker = TestPicker()
      ..result = FilePickerResult([
        PlatformFile(name: 'a.txt', path: '/tmp/a.txt', size: 10),
      ]);
    FilePicker.platform = picker;
    final api = FileApi()
      ..upload = (_) async => throw const SocketException('connection lost');
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: FileCenterPage()),
      ),
    );
    await tester.tap(find.text('选择文件上传'));
    await tester.pump();
    expect(find.textContaining('上传失败'), findsOneWidget);
    expect(find.textContaining('connection lost'), findsOneWidget);
    expect(find.text('a.txt'), findsNothing);
  });

  testWidgets('文件中心上传中退出再进入不会带回列表', (tester) async {
    final upload = Completer<Map<String, dynamic>>();
    final picker = TestPicker()
      ..result = FilePickerResult([
        PlatformFile(name: 'a.txt', path: '/tmp/a.txt', size: 10),
      ]);
    FilePicker.platform = picker;
    final api = FileApi()..upload = (_) => upload.future;
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: FileCenterPage()),
      ),
    );
    await tester.tap(find.text('选择文件上传'));
    await tester.pump();
    expect(find.text('上传中...'), findsOneWidget);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: Text('离开文件中心'))),
      ),
    );
    await tester.pump();

    upload.complete({
      'id': 1,
      'filename': 'a.txt',
      'file_size': 10,
      'content_type': 'text/plain',
      'created_at': '2026-01-01T00:00:00',
      'download_url': '/api/v1/files/1/download',
    });
    await tester.pump();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: FileCenterPage()),
      ),
    );
    await tester.pump();
    expect(find.text('离开文件中心'), findsNothing);
    expect(find.text('a.txt'), findsNothing);
    expect(find.text('上传完成'), findsNothing);
    expect(find.text('选择文件上传'), findsOneWidget);
  });

  testWidgets('未选择文件不会上传', (tester) async {
    var uploads = 0;
    FilePicker.platform = TestPicker();
    final api = FileApi()
      ..upload = (_) async {
        uploads += 1;
        return {
          'id': 1,
          'filename': 'a.txt',
          'file_size': 10,
          'content_type': 'text/plain',
          'created_at': '2026-01-01T00:00:00',
          'download_url': '/api/v1/files/1/download',
        };
      };
    await tester.pumpWidget(
      ProviderScope(
        overrides: [authenticatedClientProvider.overrideWithValue(api)],
        child: const MaterialApp(home: FileCenterPage()),
      ),
    );
    await tester.tap(find.text('选择文件上传'));
    await tester.pump();
    expect(uploads, 0);
    expect(find.text('上传完成'), findsNothing);
  });

  testWidgets('选择文件失败显示失败原文', (tester) async {
    FilePicker.platform = TestPicker()
      ..error = const SocketException('connection lost');
    var uploads = 0;
    final api = FileApi()
      ..upload = (_) async {
        uploads += 1;
        return {
          'id': 1,
          'filename': 'a.txt',
          'file_size': 10,
          'content_type': 'text/plain',
          'created_at': '2026-01-01T00:00:00',
          'download_url': '/api/v1/files/1/download',
        };
      };
    await tester.pumpWidget(
      ProviderScope(
        overrides: [authenticatedClientProvider.overrideWithValue(api)],
        child: const MaterialApp(home: FileCenterPage()),
      ),
    );
    await tester.tap(find.text('选择文件上传'));
    await tester.pump();
    expect(find.textContaining('选择文件失败'), findsOneWidget);
    expect(find.textContaining('connection lost'), findsOneWidget);
    expect(uploads, 0);
    expect(find.text('上传中...'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('选择文件后离开页面不再对已销毁状态设值', (tester) async {
    final picker = TestPicker()..pending = Completer<FilePickerResult?>();
    FilePicker.platform = picker;
    final api = FileApi();
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: FileCenterPage()),
      ),
    );
    await tester.tap(find.text('选择文件上传'));
    await tester.pump();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: Text('离开文件中心'))),
      ),
    );
    await tester.pump();
    picker.pending!.complete(
      FilePickerResult([
        PlatformFile(name: 'a.txt', path: '/tmp/a.txt', size: 10),
      ]),
    );
    await tester.pump();
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('文件中心下载网络断开显示失败', (tester) async {
    FilePicker.platform = TestPicker()
      ..result = FilePickerResult([
        PlatformFile(name: 'a.txt', path: '/tmp/a.txt', size: 10),
      ]);
    final api = FileApi()
      ..downloadSend = (_) async =>
          throw const SocketException('connection lost');
    await tester.pumpWidget(
      ProviderScope(
        overrides: [authenticatedClientProvider.overrideWithValue(api)],
        child: const MaterialApp(home: FileCenterPage()),
      ),
    );
    await tester.tap(find.text('选择文件上传'));
    await tester.pump();
    await tester.pump();
    expect(find.text('a.txt'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.download));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('下载失败'), findsOneWidget);
    expect(find.textContaining('connection lost'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('下载进行中上传按钮不会误显示上传中，失败后可重试', (tester) async {
    final pending = Completer<http.StreamedResponse>();
    final api = FileApi()
      ..initialFiles = [
        {
          'id': 1,
          'filename': 'a.txt',
          'file_size': 10,
          'created_at': '2026-01-01T00:00:00',
        },
      ]
      ..downloadSend = (_) => pending.future;
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: FileCenterPage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byIcon(Icons.download));
    await tester.pump();

    expect(find.text('下载中...'), findsOneWidget);
    // The upload button used to claim an upload was running because the same
    // `busy` flag covered downloads too.
    expect(find.text('上传中...'), findsNothing);
    expect(find.text('选择文件上传'), findsOneWidget);

    pending.completeError(const SocketException('connection lost'));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('下载失败'), findsOneWidget);
    expect(find.byKey(const Key('fileCenterRetryButton')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('重复上传已存在的文件给出明确提示且不新增条目', (tester) async {
    FilePicker.platform = TestPicker()
      ..result = FilePickerResult([
        PlatformFile(name: 'a.txt', path: '/tmp/a.txt', size: 10),
      ]);
    final record = {
      'id': 1,
      'filename': 'a.txt',
      'file_size': 10,
      'created_at': '2026-01-01T00:00:00',
    };
    final api = FileApi()
      ..initialFiles = [record]
      ..upload = (_) async => record;
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: FileCenterPage()),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('a.txt'), findsOneWidget);

    await tester.tap(find.text('选择文件上传'));
    await tester.pump();
    await tester.pump();

    expect(find.text('该文件已存在，未重复上传'), findsOneWidget);
    // The backend returns the same record for identical content; the list must
    // still show a single entry instead of duplicating it.
    expect(find.text('a.txt'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('下载完成后保存到公共下载目录，不展示私有目录路径', (tester) async {
    FilePicker.platform = TestPicker()
      ..result = FilePickerResult([
        PlatformFile(name: 'a.txt', path: '/tmp/a.txt', size: 10),
      ]);
    final shared = <String>[];
    final api = FileApi()
      ..downloadSend = (_) async =>
          http.StreamedResponse(Stream.value(const [1, 2, 3]), 200);
    final container = ProviderContainer(
      overrides: [
        authenticatedClientProvider.overrideWithValue(api),
        downloadsSaverProvider.overrideWithValue(
          FakeDownloadsSaver(saved: 'Download/a.txt'),
        ),
        fileDownloadWriterProvider.overrideWithValue(
          (response, name) async => '/tmp/$name',
        ),
        fileSharerProvider.overrideWithValue(
          FileSharer(
            share: (path, {subject}) async {
              shared.add('$path|$subject');
            },
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: FileCenterPage()),
      ),
    );
    await tester.tap(find.text('选择文件上传'));
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.download));
    await tester.pump();
    await tester.pumpAndSettle();

    expect(find.text('已保存到下载目录'), findsOneWidget);
    expect(find.textContaining('/tmp/'), findsNothing);
    expect(shared, isEmpty);
  });

  testWidgets('无法直接保存时退回分享并说明用途', (tester) async {
    FilePicker.platform = TestPicker()
      ..result = FilePickerResult([
        PlatformFile(name: 'a.txt', path: '/tmp/a.txt', size: 10),
      ]);
    final shared = <String>[];
    final api = FileApi()
      ..downloadSend = (_) async =>
          http.StreamedResponse(Stream.value(const [1, 2, 3]), 200);
    final container = ProviderContainer(
      overrides: [
        authenticatedClientProvider.overrideWithValue(api),
        downloadsSaverProvider.overrideWithValue(FakeDownloadsSaver()),
        fileDownloadWriterProvider.overrideWithValue(
          (response, name) async => '/tmp/$name',
        ),
        fileSharerProvider.overrideWithValue(
          FileSharer(
            share: (path, {subject}) async {
              shared.add('$path|$subject');
            },
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: FileCenterPage()),
      ),
    );
    await tester.tap(find.text('选择文件上传'));
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.download));
    await tester.pump();
    await tester.pumpAndSettle();

    expect(find.text('下载完成，请选择要使用的应用'), findsOneWidget);
    expect(find.textContaining('/tmp/'), findsNothing);
    expect(shared, hasLength(1));
    expect(shared.single, endsWith('a.txt|a.txt'));
  });

  testWidgets('文件中心下载中退出再进入不会带回列表', (tester) async {
    final pending = Completer<http.StreamedResponse>();
    FilePicker.platform = TestPicker()
      ..result = FilePickerResult([
        PlatformFile(name: 'a.txt', path: '/tmp/a.txt', size: 10),
      ]);
    final api = FileApi()..downloadSend = (_) => pending.future;
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: FileCenterPage()),
      ),
    );
    await tester.tap(find.text('选择文件上传'));
    await tester.pump();
    await tester.pump();
    expect(find.text('a.txt'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.download));
    await tester.pump();
    expect(find.text('下载中...'), findsOneWidget);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: Text('离开文件中心'))),
      ),
    );
    await tester.pump();
    pending.completeError(const SocketException('connection lost'));
    await tester.pump();
    await tester.pump();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: FileCenterPage()),
      ),
    );
    await tester.pump();
    expect(find.text('a.txt'), findsNothing);
    expect(find.textContaining('下载失败'), findsNothing);
    expect(find.text('选择文件上传'), findsOneWidget);
  });

  testWidgets('空列表说明展示账号全部文件且不含其他账号', (tester) async {
    final api = FileApi();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [authenticatedClientProvider.overrideWithValue(api)],
        child: const MaterialApp(home: FileCenterPage()),
      ),
    );
    expect(find.text('尚未上传文件'), findsOneWidget);
    expect(find.textContaining('当前账号上传的全部文件（含历史会话）'), findsOneWidget);
    expect(find.textContaining('其他账号的文件不会出现'), findsOneWidget);
    expect(find.textContaining('若系统文件选择器是网格视图'), findsOneWidget);
  });

  testWidgets('长文件名可点击查看完整详情', (tester) async {
    const longName =
        'project-17953315130781-very-long-name-that-gets-truncated.txt';
    FilePicker.platform = TestPicker()
      ..result = FilePickerResult([
        PlatformFile(name: 'a.txt', path: '/tmp/a.txt', size: 10),
      ]);
    final api = FileApi()
      ..upload = (_) async => {
        'id': 17953315130781,
        'filename': longName,
        'file_size': 10,
        'created_at': '2026-01-01T00:00:00',
      };
    await tester.pumpWidget(
      ProviderScope(
        overrides: [authenticatedClientProvider.overrideWithValue(api)],
        child: const MaterialApp(home: FileCenterPage()),
      ),
    );
    await tester.tap(find.text('选择文件上传'));
    await tester.pump();
    await tester.pump();

    await tester.tap(find.text(longName));
    await tester.pumpAndSettle();

    final dialog = find.byType(AlertDialog);
    expect(find.text('文件详情'), findsOneWidget);
    expect(
      find.descendant(of: dialog, matching: find.text(longName)),
      findsOneWidget,
    );
    expect(
      find.descendant(of: dialog, matching: find.textContaining('文件 ID：')),
      findsOneWidget,
    );
    // 详情弹窗应提供下载/分享/删除操作，而不是只有「关闭」。
    expect(
      find.descendant(of: dialog, matching: find.text('下载')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: dialog, matching: find.text('分享')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: dialog, matching: find.text('删除')),
      findsOneWidget,
    );
  });

  testWidgets('切回文件中心时重新拉取列表', (tester) async {
    final api = FileApi()
      ..initialFiles = [
        {
          'id': 1,
          'filename': 'a.txt',
          'file_size': 10,
          'created_at': '2026-01-01T00:00:00',
        },
      ];
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: FileCenterPage()),
      ),
    );
    await tester.pumpAndSettle();
    final initialCalls = api.listCalls;

    // 页面常驻 IndexedStack，切到别处再切回应触发一次重新加载。
    container.read(activeCapabilityProvider.notifier).state = 'tasks';
    await tester.pump();
    container.read(activeCapabilityProvider.notifier).state = 'files';
    await tester.pumpAndSettle();

    expect(api.listCalls, greaterThan(initialCalls));
  });

  testWidgets('文件行元信息保持单行且文件名最多两行不悬挂分隔符', (tester) async {
    final api = FileApi()
      ..initialFiles = [
        {
          'id': 11,
          'filename': 'Solar power in Japan, 5 slides, English.pptx',
          'file_size': 37 * 1024,
          'created_at': '2026-12-08T12:50:00',
        },
      ];
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: FileCenterPage()),
      ),
    );
    await tester.pumpAndSettle();

    final name = tester.widget<Text>(
      find.text('Solar power in Japan, 5 slides, English.pptx'),
    );
    expect(name.maxLines, 2);
    final meta = tester.widget<Text>(find.byKey(const Key('fileMeta_11')));
    expect(meta.maxLines, 1);
    expect(meta.data, '37 KB · 2026-12-08 12:50');
    expect(meta.data!.endsWith('·'), isFalse);
    // The old row measured ~230px tall; keep the card compact enough to show
    // several files per screen.
    expect(
      tester.getSize(find.byKey(const Key('fileRow_11'))).height,
      lessThan(150),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('同名文件用来源标签区分', (tester) async {
    final api = FileApi()
      ..initialFiles = [
        {
          'id': 21,
          'filename': 'report.txt',
          'file_size': 36,
          'created_at': '2026-12-06T09:00:00',
          'conversation_id': 8,
        },
        {
          'id': 22,
          'filename': 'report.txt',
          'file_size': 17,
          'created_at': '2026-12-06T09:00:00',
        },
      ];
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: FileCenterPage()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('report.txt'), findsNWidgets(2));
    expect(find.text('会话 8'), findsOneWidget);
    expect(find.text('文件 #22'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('搜索、类型筛选与排序会收窄列表', (tester) async {
    final api = FileApi()
      ..initialFiles = [
        {
          'id': 31,
          'filename': 'alpha.txt',
          'file_size': 10,
          'created_at': '2026-12-05T10:00:00',
        },
        {
          'id': 32,
          'filename': 'beta.png',
          'file_size': 2048,
          'created_at': '2026-12-07T10:00:00',
        },
        {
          'id': 33,
          'filename': 'gamma.txt',
          'file_size': 30,
          'created_at': '2026-12-06T10:00:00',
        },
      ];
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: FileCenterPage()),
      ),
    );
    await tester.pumpAndSettle();

    // Newest first by default.
    var rows = tester
        .widgetList<Card>(find.byType(Card))
        .map((card) => card.key)
        .whereType<ValueKey<String>>()
        .map((key) => key.value)
        .toList();
    expect(rows, ['fileRow_32', 'fileRow_33', 'fileRow_31']);

    await tester.enterText(find.byKey(const Key('fileCenterSearch')), 'gamma');
    await tester.pumpAndSettle();
    expect(find.text('gamma.txt'), findsOneWidget);
    expect(find.text('alpha.txt'), findsNothing);
    expect(find.text('beta.png'), findsNothing);

    await tester.tap(find.byKey(const Key('fileCenterSearchClear')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('图片'));
    await tester.pumpAndSettle();
    expect(find.text('beta.png'), findsOneWidget);
    expect(find.text('alpha.txt'), findsNothing);

    await tester.tap(find.text('全部'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('fileCenterSort')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('文件名').last);
    await tester.pumpAndSettle();
    rows = tester
        .widgetList<Card>(find.byType(Card))
        .map((card) => card.key)
        .whereType<ValueKey<String>>()
        .map((key) => key.value)
        .toList();
    expect(rows, ['fileRow_31', 'fileRow_32', 'fileRow_33']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('刷新显示加载态并提示已刷新', (tester) async {
    final pending = Completer<List<Map<String, dynamic>>>();
    final api = FileApi()
      ..initialFiles = [
        {
          'id': 41,
          'filename': 'a.txt',
          'file_size': 10,
          'created_at': '2026-01-01T00:00:00',
        },
      ];
    var calls = 0;
    final container = ProviderContainer(
      overrides: [authenticatedClientProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: FileCenterPage()),
      ),
    );
    await tester.pumpAndSettle();
    final initialCalls = api.listCalls;
    calls = initialCalls;

    api.listOverride = () {
      calls++;
      return pending.future;
    };
    await tester.tap(find.byTooltip('刷新文件列表'));
    await tester.pump();
    expect(find.byKey(const Key('fileCenterRefreshSpinner')), findsOneWidget);

    pending.complete(const []);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('fileCenterRefreshSpinner')), findsNothing);
    expect(find.text('已刷新文件列表'), findsOneWidget);
    expect(api.listCalls, greaterThan(initialCalls));
    expect(calls, greaterThan(initialCalls));
    expect(tester.takeException(), isNull);
  });

  testWidgets('分享按钮下载后调用系统分享', (tester) async {
    FilePicker.platform = TestPicker()
      ..result = FilePickerResult([
        PlatformFile(name: 'a.txt', path: '/tmp/a.txt', size: 10),
      ]);
    final shared = <String>[];
    final api = FileApi()
      ..downloadSend = (_) async =>
          http.StreamedResponse(Stream.value(const [1, 2, 3]), 200);
    final container = ProviderContainer(
      overrides: [
        authenticatedClientProvider.overrideWithValue(api),
        fileDownloadWriterProvider.overrideWithValue(
          (response, name) async => '/tmp/$name',
        ),
        fileSharerProvider.overrideWithValue(
          FileSharer(
            share: (path, {subject}) async {
              shared.add('$path|$subject');
            },
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: FileCenterPage()),
      ),
    );
    await tester.tap(find.text('选择文件上传'));
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byIcon(Icons.share_outlined));
    await tester.pump();
    await tester.pumpAndSettle();

    expect(shared, hasLength(1));
    expect(shared.single, endsWith('a.txt|a.txt'));
    expect(find.text('已打开分享面板'), findsOneWidget);
  });

  testWidgets('分享时先显示下载进度再显示打开面板', (tester) async {
    FilePicker.platform = TestPicker()
      ..result = FilePickerResult([
        PlatformFile(name: 'a.txt', path: '/tmp/a.txt', size: 10),
      ]);
    final download = Completer<http.StreamedResponse>();
    final shared = Completer<void>();
    final api = FileApi()..downloadSend = (_) => download.future;
    final container = ProviderContainer(
      overrides: [
        authenticatedClientProvider.overrideWithValue(api),
        fileDownloadWriterProvider.overrideWithValue(
          (response, name) async => '/tmp/$name',
        ),
        fileSharerProvider.overrideWithValue(
          FileSharer(share: (path, {subject}) => shared.future),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: FileCenterPage()),
      ),
    );
    await tester.tap(find.text('选择文件上传'));
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byIcon(Icons.share_outlined));
    await tester.pump();

    expect(find.text('正在下载文件...'), findsOneWidget);
    expect(find.byKey(const Key('fileCenterProgress')), findsOneWidget);

    download.complete(
      http.StreamedResponse(Stream.value(const [1, 2, 3]), 200),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('正在打开分享面板...'), findsOneWidget);
    expect(find.byKey(const Key('fileCenterProgress')), findsOneWidget);

    shared.complete();
    await tester.pump();
    await tester.pump();
    expect(find.text('已打开分享面板'), findsOneWidget);
    expect(find.byKey(const Key('fileCenterProgress')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('删除文件需确认并从列表移除', (tester) async {
    FilePicker.platform = TestPicker()
      ..result = FilePickerResult([
        PlatformFile(name: 'a.txt', path: '/tmp/a.txt', size: 10),
      ]);
    final api = FileApi();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [authenticatedClientProvider.overrideWithValue(api)],
        child: const MaterialApp(home: FileCenterPage()),
      ),
    );
    await tester.tap(find.text('选择文件上传'));
    await tester.pump();
    await tester.pump();

    await tester.tap(find.byIcon(Icons.delete_outline));
    await tester.pumpAndSettle();
    expect(find.text('删除文件'), findsOneWidget);
    expect(api.deleteCalls, isEmpty);

    await tester.tap(find.widgetWithText(FilledButton, '删除'));
    await tester.pump();
    await tester.pumpAndSettle();

    expect(api.deleteCalls, [1]);
    expect(find.text('a.txt'), findsNothing);
    expect(find.text('尚未上传文件'), findsOneWidget);
    expect(find.text('文件已删除'), findsOneWidget);
  });
}
