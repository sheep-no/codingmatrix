import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:codingmatrix_desktop/infrastructure/auth/authenticated_client.dart';
import 'package:codingmatrix_desktop/infrastructure/auth/cloud_auth_client.dart';
import 'package:codingmatrix_desktop/infrastructure/export/downloads_saver.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:codingmatrix_desktop/application/image_generation_controller.dart';
import 'package:codingmatrix_desktop/application/auth_controller.dart';
import 'package:codingmatrix_desktop/application/provider_key_controller.dart';
import 'package:codingmatrix_desktop/domain/models/image_generation.dart';
import 'package:codingmatrix_desktop/domain/models/provider_key.dart';
import 'package:codingmatrix_desktop/infrastructure/image/image_generation_client.dart';
import 'package:codingmatrix_desktop/infrastructure/provider/provider_key_client.dart';
import 'package:codingmatrix_desktop/presentation/image_generation_page.dart';
import 'package:file_picker/file_picker.dart';

import 'agent_delivery_test.dart' show DeliveryApi;
import 'auth_session_test.dart' show Fixture;
import 'module_lifecycle_test.dart' show ModuleAuth;

const key = ProviderKeySummary(
  token: 'test-ref',
  provider: 'siliconflow',
  status: 'valid',
  enabled: true,
  expiresAt: null,
);
const openAiKey = ProviderKeySummary(
  token: 'test-openai-ref',
  provider: 'openai',
  status: 'valid',
  enabled: true,
  expiresAt: null,
);
const disabledKey = ProviderKeySummary(
  token: 'test-ref',
  provider: 'siliconflow',
  status: 'valid',
  enabled: false,
  expiresAt: null,
);
const pixel =
    'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aL1sAAAAASUVORK5CYII=';

class ImageKeys extends ProviderKeyController {
  ImageKeys()
    : super(ProviderKeyClient(DeliveryApi((_, __, ___) async => null))) {
    state = const ProviderKeyState(items: [key], selectedToken: 'test-ref');
  }
}

class NoImageKeys extends ProviderKeyController {
  NoImageKeys()
    : super(ProviderKeyClient(DeliveryApi((_, __, ___) async => null))) {
    state = const ProviderKeyState();
  }
}

class _SynchronousSaveController extends ImageGenerationController {
  _SynchronousSaveController(super.client, this.savedPath);

  final String savedPath;

  @override
  Future<void> save(int index) async {
    final image = state.images[index];
    state = ImageGenerationState(
      cached: state.cached,
      images: [...state.images]
        ..[index] = GeneratedImage(
          source: image.source,
          bytes: image.bytes,
          savedPath: savedPath,
        ),
    );
  }
}

class TestImagePicker extends FilePicker {
  TestImagePicker(this.path);
  final String path;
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
    picks++;
    if (pending != null) return pending!.future;
    return FilePickerResult([
      PlatformFile(name: 'ref.png', path: path, size: 10),
    ]);
  }
}

void main() {
  // 图生图/局部重绘改为 multipart 上传后会真实读取参考图与蒙版文件，
  // 测试里先落盘一份最小 PNG。
  setUpAll(() {
    final bytes = base64Decode(pixel.split(',').last);
    File('/tmp/ref.png').writeAsBytesSync(bytes);
    File('/tmp/mask.png').writeAsBytesSync(bytes);
  });

  // 生成后不再自动滚动，结果卡位于表单下方，测试需要主动滚到结果。
  Future<void> scrollTo(WidgetTester tester, Finder finder) async {
    final scrollable = find
        .descendant(
          of: find.byKey(const Key('imageGenerationScroll')),
          matching: find.byType(Scrollable),
        )
        .first;
    await tester.scrollUntilVisible(finder, 300, scrollable: scrollable);
    await tester.pumpAndSettle();
  }

  test(
    'cached resource uses authenticated route and saves exact bytes',
    () async {
      final fixture = Fixture();
      await fixture.login();
      final bytes = base64Decode(pixel.split(',').last);
      final transport = MockClient((request) async {
        expect(request.url.path, '/api/v1/kolors/resources/kolors_123.png');
        expect(request.headers['authorization'], startsWith('Bearer '));
        return http.Response.bytes(bytes, 200);
      });
      final folder = await Directory('/tmp/opencode').createTemp('image-save-');
      addTearDown(() => folder.delete(recursive: true));
      final client = ImageGenerationClient(
        AuthenticatedClient(fixture.auth, transport),
        directory: () async => folder,
      );
      final downloaded = await client.read(
        '/server/generated_images/kolors_123.png',
      );
      final path = await client.save(downloaded, () => true);
      expect(await File(path).readAsBytes(), bytes);
      expect(path, endsWith('.png'));
      await expectLater(client.save(bytes, () => false), throwsStateError);
      expect(await folder.list().length, 1);
    },
  );

  testWidgets('保存图片后写入系统下载目录，通道失败时明确提示', (tester) async {
    tester.view.physicalSize = const Size(360, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final calls = <MethodCall>[];
    const channel = MethodChannel('codingmatrix/downloads');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return 'Download/${call.arguments['fileName']}';
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null),
    );
    final folder = Directory('/tmp/opencode').createTempSync('image-save-');
    addTearDown(() => folder.deleteSync(recursive: true));
    final client = ImageGenerationClient(
      DeliveryApi(
        (_, __, ___) async => {
          'success': true,
          'images': [pixel],
        },
      ),
      directory: () async => folder,
    );
    final savedPath = '${folder.path}/image-1.png';
    final container = ProviderContainer(
      overrides: [
        imageGenerationControllerProvider.overrideWith(
          (_) => _SynchronousSaveController(client, savedPath),
        ),
        providerKeyControllerProvider.overrideWith((_) => ImageKeys()),
        downloadsSaverProvider.overrideWithValue(
          DownloadsSaver(isSupported: () => true),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ImageGenerationPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('imagePrompt')), '山');
    await tester.ensureVisible(find.byKey(const Key('imageGenerate')));
    await tester.tap(find.byKey(const Key('imageGenerate')));
    await tester.pumpAndSettle();
    await scrollTo(tester, find.text('保存图片'));
    expect(find.text('保存图片'), findsOneWidget);
    expect(find.byIcon(Icons.download_rounded), findsOneWidget);
    await tester.ensureVisible(find.byKey(const Key('imageSave-0')));
    await tester.tap(find.byKey(const Key('imageSave-0')));
    await tester.pumpAndSettle();
    await scrollTo(tester, find.byKey(const Key('imageSaveNotice')));

    expect(find.textContaining('已保存到 Download/'), findsOneWidget);
    expect(find.textContaining(folder.path), findsNothing);
    expect(find.textContaining('应用内副本'), findsNothing);
    expect(calls, hasLength(1));
    expect(calls.single.method, 'save');
    expect(calls.single.arguments['mimeType'], 'image/png');
    expect('${calls.single.arguments['fileName']}', endsWith('.png'));
    expect(calls.single.arguments['sourcePath'], savedPath);

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          throw PlatformException(code: 'save_failed', message: '下载文件大小校验失败');
        });
    await tester.ensureVisible(find.byKey(const Key('imageSave-0')));
    await tester.tap(find.byKey(const Key('imageSave-0')));
    await tester.pumpAndSettle();
    await scrollTo(tester, find.byKey(const Key('imageSaveNotice')));

    // 通道失败时退回应用内副本提示，不再暴露原始异常。
    expect(find.textContaining('已保存到应用文档'), findsOneWidget);
    expect(find.textContaining('已保存到 Download/'), findsNothing);
  });

  test('Kolors sends canonical parameters and handles cached paths', () async {
    final api = DeliveryApi((path, method, body) async {
      expect(path, '/api/v1/kolors/text-to-image');
      expect(method, 'POST');
      expect(body, {
        'prompt': '山',
        'negative_prompt': '',
        'width': 512,
        'height': 512,
        'num_inferences': 20,
        'guidance_scale': 7.5,
        'num_images': 1,
        'seed': 42,
        'api_key_token': 'test-ref',
      });
      return {
        'success': true,
        'images': [],
        'paths': ['generated_images/kolors_123.png'],
        'cached': true,
      };
    });
    final client = ImageGenerationClient(api);
    final result = await client.generate(
      const ImageGenerationInput(
        prompt: ' 山 ',
        width: 512,
        height: 512,
        steps: 20,
        seed: 42,
      ),
      'test-ref',
    );
    expect(result.cached, true);
    expect(result.sources.single, 'generated_images/kolors_123.png');
    expect(await client.read(pixel), base64Decode(pixel.split(',').last));
    await expectLater(
      client.read('https://other.example/image.png'),
      throwsStateError,
    );
  });
  test('快捷生成把 prompt 和 style 放在查询参数而不是请求体', () async {
    final requests = <Uri>[];
    final bodies = <Object?>[];
    final client = ImageGenerationClient(
      DeliveryApi((path, method, body) async {
        expect(method, 'POST');
        requests.add(Uri.parse(path));
        bodies.add(body);
        return {
          'success': true,
          'paths': ['generated_images/kolors_123.png'],
        };
      }),
    );
    for (final mode in ['avatar', 'landscape', 'icon']) {
      final result = await client.shortcut(mode, '红色 头像', 'anime', 'test-ref');
      expect(result.sources.single, 'generated_images/kolors_123.png');
    }
    expect(requests.map((uri) => uri.path), [
      '/api/v1/kolors/avatar',
      '/api/v1/kolors/landscape',
      '/api/v1/kolors/icon',
    ]);
    for (final uri in requests) {
      expect(uri.queryParameters, {
        'prompt': '红色 头像',
        'style': 'anime',
        'api_key_token': 'test-ref',
      });
    }
    expect(bodies, [null, null, null]);
  });

  test('business failure and empty success are rejected', () async {
    for (final result in [
      {'success': false},
      {'success': true, 'images': []},
    ]) {
      final client = ImageGenerationClient(
        DeliveryApi((_, __, ___) async => result),
      );
      await expectLater(
        client.generate(const ImageGenerationInput(prompt: 'x'), 'ref'),
        throwsStateError,
      );
    }
  });
  test(
    'one submission while waiting and disposal ignores late results',
    () async {
      final pending = Completer<Object?>();
      var calls = 0;
      final controller = ImageGenerationController(
        ImageGenerationClient(
          DeliveryApi((_, __, ___) {
            calls++;
            return pending.future;
          }),
        ),
      );
      final run = controller.generate(
        const ImageGenerationInput(prompt: 'x'),
        key,
      );
      await controller.generate(const ImageGenerationInput(prompt: 'x'), key);
      expect(calls, 1);
      expect(controller.state.busy, true);
      controller.dispose();
      pending.complete({
        'success': true,
        'images': [pixel],
      });
      await run;
    },
  );
  test(
    'invalid authorization sends no POST and failed image preserves result',
    () async {
      var calls = 0;
      final controller = ImageGenerationController(
        ImageGenerationClient(
          DeliveryApi((_, __, ___) async {
            calls++;
            return {
              'success': true,
              'images': ['unsupported'],
            };
          }),
        ),
      );
      await controller.generate(const ImageGenerationInput(prompt: 'x'), null);
      expect(calls, 0);
      expect(controller.state.error, isNotNull);
      await controller.generate(const ImageGenerationInput(prompt: 'x'), key);
      expect(controller.state.images.single.error, isNotNull);
      expect(controller.state.busy, false);
      await controller.reload(0);
      expect(calls, 1);
      controller.dispose();
    },
  );
  test('backend 401 maps to the authorization guide', () async {
    final controller = ImageGenerationController(
      ImageGenerationClient(
        DeliveryApi((_, __, ___) async {
          throw CloudAuthException('SiliconFlow Key 已失效', statusCode: 401);
        }),
      ),
    );

    await controller.generate(const ImageGenerationInput(prompt: 'x'), key);

    expect(controller.state.needsAuthorization, isTrue);
    expect(controller.state.busy, isFalse);
    controller.dispose();
  });
  testWidgets('compact form validates and displays generation results', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final client = ImageGenerationClient(
      DeliveryApi(
        (_, __, ___) async => {
          'success': true,
          'images': [pixel],
        },
      ),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          imageGenerationControllerProvider.overrideWith(
            (_) => ImageGenerationController(client),
          ),
          providerKeyControllerProvider.overrideWith((_) => ImageKeys()),
        ],
        child: const MaterialApp(home: ImageGenerationPage()),
      ),
    );
    await tester.ensureVisible(find.byKey(const Key('imageGenerate')));
    await tester.tap(find.byKey(const Key('imageGenerate')));
    await tester.pump();
    expect(find.text('请输入画面描述'), findsOneWidget);
    await tester.enterText(find.byKey(const Key('imagePrompt')), '山');
    await tester.ensureVisible(find.byKey(const Key('imageGenerate')));
    await tester.tap(find.byKey(const Key('imageGenerate')));
    await tester.pumpAndSettle();
    await scrollTo(tester, find.text('图片 1'));
    expect(find.text('图片 1'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('出图后六项参数仍在结果上方且可继续微调', (tester) async {
    tester.view.physicalSize = const Size(360, 2000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final client = ImageGenerationClient(
      DeliveryApi(
        (_, __, ___) async => {
          'success': true,
          'images': [pixel],
        },
      ),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          imageGenerationControllerProvider.overrideWith(
            (_) => ImageGenerationController(client),
          ),
          providerKeyControllerProvider.overrideWith((_) => ImageKeys()),
        ],
        child: const MaterialApp(home: ImageGenerationPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('imagePrompt')), '山');
    await tester.ensureVisible(find.byKey(const Key('imageGenerate')));
    await tester.tap(find.byKey(const Key('imageGenerate')));
    await tester.pumpAndSettle();
    await scrollTo(tester, find.text('图片 1'));

    // 结果出来后，六个参数控件仍在同一页面，无需退出重进即可修改。
    for (final field in [
      'imagePrompt',
      'imageNegativePrompt',
      'imageSizeDropdown',
      'imageCountDropdown',
      'imageStepsSlider',
      'imageGuidanceSlider',
    ]) {
      expect(find.byKey(Key(field)), findsOneWidget, reason: field);
    }
    await tester.enterText(find.byKey(const Key('imagePrompt')), '改成雪山');
    expect(
      tester.widget<TextFormField>(find.byKey(const Key('imagePrompt'))).controller?.text,
      '改成雪山',
    );
    expect(tester.takeException(), isNull);
  });

  test('生成请求网络断开后退出忙碌并显示错误', () async {
    final controller = ImageGenerationController(
      ImageGenerationClient(
        DeliveryApi(
          (_, __, ___) async => throw const SocketException('connection lost'),
        ),
      ),
    );
    await controller.generate(const ImageGenerationInput(prompt: '山'), key);
    expect(controller.state.error, '生成请求失败或结果未知，请确认后手动提交');
    expect(controller.state.busy, false);
    expect(controller.state.images, isEmpty);
    controller.dispose();
  });

  test('图生图网络断开显示具体原因', () async {
    final controller = ImageGenerationController(
      ImageGenerationClient(
        DeliveryApi((path, method, body) async {
          expect(path, '/api/v1/kolors/image-to-image');
          expect(method, 'POST');
          // 参考图改为 multipart 上传，JSON body 不再携带字段。
          expect(body, isNull);
          throw const SocketException('connection lost');
        }),
      ),
    );
    await controller.imageToImage('/tmp/ref.png', '山', key);
    expect(controller.state.error, '图生图失败：网络连接中断，请检查网络后重试');
    expect(controller.state.busy, false);
    expect(controller.state.images, isEmpty);
    controller.dispose();
  });

  test('局部重绘网络断开显示具体原因', () async {
    final controller = ImageGenerationController(
      ImageGenerationClient(
        DeliveryApi((path, method, body) async {
          expect(path, '/api/v1/kolors/inpaint');
          expect(method, 'POST');
          expect(body, isNull);
          throw const SocketException('connection lost');
        }),
      ),
    );
    await controller.inpaint('/tmp/ref.png', '/tmp/mask.png', '山', key);
    expect(controller.state.error, '局部重绘失败：网络连接中断，请检查网络后重试');
    expect(controller.state.busy, false);
    expect(controller.state.images, isEmpty);
    controller.dispose();
  });

  test('图生图拒绝非 SiliconFlow 授权并提示', () async {
    var requests = 0;
    final controller = ImageGenerationController(
      ImageGenerationClient(
        DeliveryApi((_, __, ___) async {
          requests++;
          return null;
        }),
      ),
    );
    await controller.imageToImage('/tmp/ref.png', '山', openAiKey);
    expect(requests, 0);
    expect(controller.state.error, '请选择可用的 SiliconFlow 授权');
    expect(controller.state.images, isEmpty);
    controller.dispose();
  });

  test('图生图缺少描述时给出校验提示且不发请求', () async {
    var requests = 0;
    final controller = ImageGenerationController(
      ImageGenerationClient(
        DeliveryApi((_, __, ___) async {
          requests++;
          return null;
        }),
      ),
    );

    await controller.imageToImage('/tmp/ref.png', '   ', key);

    expect(requests, 0);
    expect(controller.state.error, '请输入画面描述');
    expect(controller.state.busy, false);
    controller.dispose();
  });

  test('局部重绘拒绝非 SiliconFlow 授权并提示', () async {
    var requests = 0;
    final controller = ImageGenerationController(
      ImageGenerationClient(
        DeliveryApi((_, __, ___) async {
          requests++;
          return null;
        }),
      ),
    );
    await controller.inpaint('/tmp/ref.png', '/tmp/mask.png', '山', openAiKey);
    expect(requests, 0);
    expect(controller.state.error, '请选择可用的 SiliconFlow 授权');
    controller.dispose();
  });

  test('快捷生成遇到不可用授权会提示而不是静默无反馈', () async {
    var requests = 0;
    final controller = ImageGenerationController(
      ImageGenerationClient(
        DeliveryApi((_, __, ___) async {
          requests++;
          return null;
        }),
      ),
    );
    await controller.shortcut('avatar', '山', 'realistic', disabledKey);
    expect(requests, 0);
    expect(controller.state.error, '请选择可用的 SiliconFlow 授权');
    controller.dispose();
  });

  test('图生图中途释放会丢掉晚到的错误', () async {
    final pending = Completer<Object?>();
    final controller = ImageGenerationController(
      ImageGenerationClient(DeliveryApi((_, __, ___) => pending.future)),
    );
    final future = controller.imageToImage('/tmp/ref.png', '山', key);
    expect(controller.state.busy, true);
    controller.dispose();
    pending.completeError(const SocketException('connection lost'));
    await future;
    expect(controller.mounted, false);
  });

  testWidgets('生成中退出再进入不会保留图片', (tester) async {
    tester.view.physicalSize = const Size(360, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final pending = Completer<Object?>();
    final client = ImageGenerationClient(
      DeliveryApi((_, __, ___) => pending.future),
    );
    final container = ProviderContainer(
      overrides: [
        imageGenerationControllerProvider.overrideWith(
          (_) => ImageGenerationController(client),
        ),
        providerKeyControllerProvider.overrideWith((_) => ImageKeys()),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ImageGenerationPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('imagePrompt')), '山');
    await tester.ensureVisible(find.byKey(const Key('imageGenerate')));
    await tester.tap(find.byKey(const Key('imageGenerate')));
    await tester.pump();
    expect(find.text('正在生成或读取图片，请等待'), findsOneWidget);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: Text('离开图片'))),
      ),
    );
    await tester.pump();

    pending.complete({
      'success': true,
      'images': [pixel],
    });
    await tester.pump();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ImageGenerationPage()),
      ),
    );
    await tester.pump();
    expect(find.text('图片 1'), findsNothing);
    expect(find.text('离开图片'), findsNothing);
  });

  testWidgets('生成中网络断开显示笼统错误', (tester) async {
    tester.view.physicalSize = const Size(360, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final client = ImageGenerationClient(
      DeliveryApi(
        (_, __, ___) async => throw const SocketException('connection lost'),
      ),
    );
    final container = ProviderContainer(
      overrides: [
        imageGenerationControllerProvider.overrideWith(
          (_) => ImageGenerationController(client),
        ),
        providerKeyControllerProvider.overrideWith((_) => ImageKeys()),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ImageGenerationPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('imagePrompt')), '山');
    await tester.ensureVisible(find.byKey(const Key('imageGenerate')));
    await tester.tap(find.byKey(const Key('imageGenerate')));
    await tester.pump();
    await tester.pump();
    expect(find.text('生成请求失败或结果未知，请确认后手动提交'), findsAtLeastNWidgets(1));
    expect(find.textContaining('connection lost'), findsNothing);
    expect(find.text('正在生成或读取图片，请等待'), findsNothing);
    expect(find.text('图片 1'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('生成中退出再进入会丢掉错误', (tester) async {
    tester.view.physicalSize = const Size(360, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final pending = Completer<Object?>();
    final client = ImageGenerationClient(
      DeliveryApi((_, __, ___) => pending.future),
    );
    final container = ProviderContainer(
      overrides: [
        imageGenerationControllerProvider.overrideWith(
          (_) => ImageGenerationController(client),
        ),
        providerKeyControllerProvider.overrideWith((_) => ImageKeys()),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ImageGenerationPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('imagePrompt')), '山');
    await tester.ensureVisible(find.byKey(const Key('imageGenerate')));
    await tester.tap(find.byKey(const Key('imageGenerate')));
    await tester.pump();
    expect(find.text('正在生成或读取图片，请等待'), findsOneWidget);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: Text('离开图片'))),
      ),
    );
    await tester.pump();
    pending.completeError(const SocketException('connection lost'));
    await tester.pump();
    await tester.pump();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ImageGenerationPage()),
      ),
    );
    await tester.pump();
    expect(find.text('生成请求失败或结果未知，请确认后手动提交'), findsNothing);
    expect(find.textContaining('connection lost'), findsNothing);
    expect(find.text('图片 1'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('快捷生成网络断开显示具体原因', (tester) async {
    tester.view.physicalSize = const Size(360, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final client = ImageGenerationClient(
      DeliveryApi(
        (_, __, ___) async => throw const SocketException('connection lost'),
      ),
    );
    final container = ProviderContainer(
      overrides: [
        imageGenerationControllerProvider.overrideWith(
          (_) => ImageGenerationController(client),
        ),
        providerKeyControllerProvider.overrideWith((_) => ImageKeys()),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ImageGenerationPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('imagePrompt')), '山');
    await tester.tap(find.text('生成头像'));
    await tester.pump();
    // 胶囊只回填描述，需要再点「生成图片」才提交。
    await scrollTo(tester, find.byKey(const Key('imageGenerate')));
    await tester.tap(find.byKey(const Key('imageGenerate')));
    await tester.pump();
    expect(
      find.textContaining('生成请求失败或结果未知'),
      findsAtLeastNWidgets(1),
    );
    expect(find.textContaining('connection lost'), findsNothing);
    expect(find.text('正在生成或读取图片，请等待'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('快捷生成中退出再进入会丢掉错误', (tester) async {
    tester.view.physicalSize = const Size(360, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final pending = Completer<Object?>();
    final client = ImageGenerationClient(
      DeliveryApi((_, __, ___) => pending.future),
    );
    final container = ProviderContainer(
      overrides: [
        imageGenerationControllerProvider.overrideWith(
          (_) => ImageGenerationController(client),
        ),
        providerKeyControllerProvider.overrideWith((_) => ImageKeys()),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ImageGenerationPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('imagePrompt')), '山');
    await tester.tap(find.text('生成头像'));
    await tester.pump();
    await scrollTo(tester, find.byKey(const Key('imageGenerate')));
    await tester.tap(find.byKey(const Key('imageGenerate')));
    await tester.pump();
    expect(find.text('正在生成或读取图片，请等待'), findsOneWidget);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: Text('离开图片'))),
      ),
    );
    await tester.pump();
    pending.completeError(const SocketException('connection lost'));
    await tester.pump();
    await tester.pump();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ImageGenerationPage()),
      ),
    );
    await tester.pump();
    expect(find.textContaining('快捷图片生成失败'), findsNothing);
    expect(find.textContaining('connection lost'), findsNothing);
    expect(find.text('图片 1'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('选择参考图进行中无法再次打开选择器', (tester) async {
    tester.view.physicalSize = const Size(360, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final pending = Completer<FilePickerResult?>();
    final picker = TestImagePicker('/tmp/ref.png')..pending = pending;
    FilePicker.platform = picker;
    final container = ProviderContainer(
      overrides: [
        imageGenerationControllerProvider.overrideWith(
          (_) => ImageGenerationController(
            ImageGenerationClient(DeliveryApi((_, __, ___) async => null)),
          ),
        ),
        providerKeyControllerProvider.overrideWith((_) => ImageKeys()),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ImageGenerationPage()),
      ),
    );
    await tester.ensureVisible(find.text('选择参考图'));
    await tester.tap(find.text('选择参考图'));
    await tester.pump();
    expect(picker.picks, 1);
    await tester.tap(find.text('选择参考图'), warnIfMissed: false);
    await tester.pump();
    expect(picker.picks, 1);
    pending.complete(
      FilePickerResult([
        PlatformFile(name: 'ref.png', path: '/tmp/ref.png', size: 10),
      ]),
    );
    await tester.pump();
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('选择参考图后展示缩略图并可移除或更换', (tester) async {
    tester.view.physicalSize = const Size(360, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    FilePicker.platform = TestImagePicker('/tmp/ref.png');
    final container = ProviderContainer(
      overrides: [
        imageGenerationControllerProvider.overrideWith(
          (_) => ImageGenerationController(
            ImageGenerationClient(DeliveryApi((_, __, ___) async => null)),
          ),
        ),
        providerKeyControllerProvider.overrideWith((_) => ImageKeys()),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ImageGenerationPage()),
      ),
    );
    await tester.ensureVisible(find.text('选择参考图'));
    await tester.tap(find.text('选择参考图'));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('referenceImageCard')), findsOneWidget);
    expect(find.byKey(const Key('referenceImageThumbnail')), findsOneWidget);
    expect(find.text('来自相册'), findsOneWidget);
    expect(find.text('ref.png'), findsNothing);
    expect(find.text('用参考图生成'), findsOneWidget);
    expect(find.text('执行图生图'), findsNothing);
    expect(find.byKey(const Key('removeReferenceImage')), findsOneWidget);
    expect(find.text('更换'), findsOneWidget);
    expect(
      find.widgetWithText(OutlinedButton, '管理 Provider 授权'),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const Key('removeReferenceImage')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('referenceImageCard')), findsNothing);
    expect(find.text('生成图片'), findsOneWidget);
    expect(find.text('选择参考图'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('参考图模式缺少描述和授权时同时给出提示且不发请求', (tester) async {
    tester.view.physicalSize = const Size(360, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    var calls = 0;
    FilePicker.platform = TestImagePicker('/tmp/ref.png');
    final container = ProviderContainer(
      overrides: [
        imageGenerationControllerProvider.overrideWith(
          (_) => ImageGenerationController(
            ImageGenerationClient(
              DeliveryApi((_, __, ___) async {
                calls++;
                return {'success': true, 'images': []};
              }),
            ),
          ),
        ),
        providerKeyControllerProvider.overrideWith((_) => NoImageKeys()),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ImageGenerationPage()),
      ),
    );
    await tester.ensureVisible(find.text('选择参考图'));
    await tester.tap(find.text('选择参考图'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('imageGenerate')));
    await tester.tap(find.byKey(const Key('imageGenerate')));
    await tester.pumpAndSettle();

    expect(find.text('请输入画面描述'), findsOneWidget);
    expect(find.byKey(const Key('imageAuthorizationError')), findsOneWidget);
    expect(find.byKey(const Key('imageGoAuthorize')), findsOneWidget);
    expect(calls, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('参考图模式已授权但描述为空时弹出提示且不发请求', (tester) async {
    tester.view.physicalSize = const Size(360, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    var calls = 0;
    FilePicker.platform = TestImagePicker('/tmp/ref.png');
    final container = ProviderContainer(
      overrides: [
        imageGenerationControllerProvider.overrideWith(
          (_) => ImageGenerationController(
            ImageGenerationClient(
              DeliveryApi((_, __, ___) async {
                calls++;
                return {'success': true, 'images': []};
              }),
            ),
          ),
        ),
        providerKeyControllerProvider.overrideWith((_) => ImageKeys()),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ImageGenerationPage()),
      ),
    );
    await tester.ensureVisible(find.text('选择参考图'));
    await tester.tap(find.text('选择参考图'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('imageGenerate')));
    await tester.tap(find.byKey(const Key('imageGenerate')));
    await tester.pumpAndSettle();

    expect(find.text('请先填写画面描述'), findsOneWidget);
    expect(calls, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('快捷胶囊只填入预设描述，不自动发起生成', (tester) async {
    tester.view.physicalSize = const Size(360, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final paths = <String>[];
    final client = ImageGenerationClient(
      DeliveryApi((path, method, body) async {
        paths.add(path);
        return {
          'success': true,
          'images': [pixel],
        };
      }),
    );
    final container = ProviderContainer(
      overrides: [
        imageGenerationControllerProvider.overrideWith(
          (_) => ImageGenerationController(client),
        ),
        providerKeyControllerProvider.overrideWith((_) => ImageKeys()),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ImageGenerationPage()),
      ),
    );
    await tester.ensureVisible(find.byKey(const Key('imageShortcut-avatar')));
    await tester.tap(find.byKey(const Key('imageShortcut-avatar')));
    await tester.pump();
    await tester.pump();

    // Tapping a chip fills the description and waits for an explicit generate.
    expect(paths, isEmpty);
    expect(find.text('可爱的动漫风格头像'), findsOneWidget);
    expect(find.text('请先填写画面描述'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('图生图中退出再进入会丢掉错误', (tester) async {
    tester.view.physicalSize = const Size(360, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final pending = Completer<Object?>();
    final client = ImageGenerationClient(
      DeliveryApi((path, _, __) async {
        if (path == '/api/v1/kolors/image-to-image') return pending.future;
        return {
          'success': true,
          'images': [pixel],
        };
      }),
    );
    FilePicker.platform = TestImagePicker('/tmp/ref.png');
    final container = ProviderContainer(
      overrides: [
        imageGenerationControllerProvider.overrideWith(
          (_) => ImageGenerationController(client),
        ),
        providerKeyControllerProvider.overrideWith((_) => ImageKeys()),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ImageGenerationPage()),
      ),
    );
    await tester.ensureVisible(find.text('选择参考图'));
    await tester.tap(find.text('选择参考图'));
    await tester.pump();
    await tester.enterText(find.byKey(const Key('imagePrompt')), '山');
    await tester.ensureVisible(find.byKey(const Key('imageGenerate')));
    await tester.tap(find.byKey(const Key('imageGenerate')));
    await tester.pump();
    expect(find.text('正在生成或读取图片，请等待'), findsOneWidget);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: Text('离开图片'))),
      ),
    );
    await tester.pump();
    pending.completeError(const SocketException('connection lost'));
    await tester.pump();
    await tester.pump();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ImageGenerationPage()),
      ),
    );
    await tester.pump();
    expect(find.text('图生图失败'), findsNothing);
    expect(find.textContaining('connection lost'), findsNothing);
    expect(find.text('图片 1'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('局部重绘中退出再进入会丢掉错误', (tester) async {
    tester.view.physicalSize = const Size(360, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final pending = Completer<Object?>();
    final client = ImageGenerationClient(
      DeliveryApi((path, _, __) async {
        if (path == '/api/v1/kolors/inpaint') return pending.future;
        return {
          'success': true,
          'images': [pixel],
        };
      }),
    );
    FilePicker.platform = TestImagePicker('/tmp/ref.png');
    final container = ProviderContainer(
      overrides: [
        imageGenerationControllerProvider.overrideWith(
          (_) => ImageGenerationController(client),
        ),
        providerKeyControllerProvider.overrideWith((_) => ImageKeys()),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ImageGenerationPage()),
      ),
    );
    await tester.ensureVisible(find.text('选择参考图'));
    await tester.tap(find.text('选择参考图'));
    await tester.pump();
    await tester.ensureVisible(find.text('选择蒙版'));
    await tester.tap(find.text('选择蒙版'));
    await tester.pump();
    await tester.enterText(find.byKey(const Key('imagePrompt')), '山');
    await tester.ensureVisible(find.byKey(const Key('imageGenerate')));
    await tester.tap(find.byKey(const Key('imageGenerate')));
    await tester.pump();
    expect(find.text('正在生成或读取图片，请等待'), findsOneWidget);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: Text('离开图片'))),
      ),
    );
    await tester.pump();
    pending.completeError(const SocketException('connection lost'));
    await tester.pump();
    await tester.pump();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ImageGenerationPage()),
      ),
    );
    await tester.pump();
    expect(find.text('局部重绘失败'), findsNothing);
    expect(find.textContaining('connection lost'), findsNothing);
    expect(find.text('图片 1'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('保存中退出再进入会丢掉已保存路径和错误', (tester) async {
    tester.view.physicalSize = const Size(360, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final pending = Completer<Directory>();
    final client = ImageGenerationClient(
      DeliveryApi(
        (_, __, ___) async => {
          'success': true,
          'images': [pixel],
        },
      ),
      directory: () => pending.future,
    );
    final container = ProviderContainer(
      overrides: [
        imageGenerationControllerProvider.overrideWith(
          (_) => ImageGenerationController(client),
        ),
        providerKeyControllerProvider.overrideWith((_) => ImageKeys()),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ImageGenerationPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('imagePrompt')), '山');
    await tester.ensureVisible(find.byKey(const Key('imageGenerate')));
    await tester.tap(find.byKey(const Key('imageGenerate')));
    await tester.pumpAndSettle();
    await scrollTo(tester, find.text('图片 1'));
    expect(find.text('图片 1'), findsOneWidget);
    await tester.ensureVisible(find.byKey(const Key('imageSave-0')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('imageSave-0')));
    await tester.pump();
    expect(find.text('正在保存'), findsOneWidget);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: Text('离开图片'))),
      ),
    );
    await tester.pump();
    pending.completeError(const SocketException('connection lost'));
    await tester.pump();
    await tester.pump();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ImageGenerationPage()),
      ),
    );
    await tester.pump();
    expect(find.text('保存失败，图片预览已保留'), findsNothing);
    expect(find.textContaining('connection lost'), findsNothing);
    expect(find.textContaining('已保存：'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('选择参考图失败显示失败原文', (tester) async {
    tester.view.physicalSize = const Size(360, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    FilePicker.platform = TestImagePicker('/tmp/ref.png')
      ..error = const SocketException('connection lost');
    final client = ImageGenerationClient(
      DeliveryApi(
        (_, __, ___) async => {
          'success': true,
          'images': [pixel],
        },
      ),
    );
    final container = ProviderContainer(
      overrides: [
        imageGenerationControllerProvider.overrideWith(
          (_) => ImageGenerationController(client),
        ),
        providerKeyControllerProvider.overrideWith((_) => ImageKeys()),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ImageGenerationPage()),
      ),
    );
    await tester.ensureVisible(find.text('选择参考图'));
    await tester.tap(find.text('选择参考图'));
    await tester.pump();
    expect(find.textContaining('选择图片失败'), findsOneWidget);
    expect(find.textContaining('connection lost'), findsOneWidget);
    expect(find.text('已选择参考图'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('切换账号后旧账号选择的参考图不会写入新账号', (tester) async {
    tester.view.physicalSize = const Size(360, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final auth = ModuleAuth(Fixture())..switchAccount('alice');
    final picker = TestImagePicker('/tmp/ref.png')
      ..pending = Completer<FilePickerResult?>();
    FilePicker.platform = picker;
    final client = ImageGenerationClient(
      DeliveryApi(
        (_, __, ___) async => {
          'success': true,
          'images': [pixel],
        },
      ),
    );
    final container = ProviderContainer(
      overrides: [
        authControllerProvider.overrideWith((_) => auth),
        imageGenerationControllerProvider.overrideWith(
          (_) => ImageGenerationController(client),
        ),
        providerKeyControllerProvider.overrideWith((_) => ImageKeys()),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ImageGenerationPage()),
      ),
    );
    await tester.ensureVisible(find.text('选择参考图'));
    await tester.tap(find.text('选择参考图'));
    await tester.pump();

    auth.switchAccount('bob');
    await tester.pump();
    await tester.pump();

    picker.pending!.complete(
      FilePickerResult([
        PlatformFile(name: 'ref.png', path: '/tmp/ref.png', size: 10),
      ]),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('referenceImageCard')), findsNothing);
    expect(find.text('用参考图生成'), findsNothing);
    expect(find.text('选择参考图'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('切换账号清空参考图草稿', (tester) async {
    tester.view.physicalSize = const Size(360, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final auth = ModuleAuth(Fixture())..switchAccount('alice');
    FilePicker.platform = TestImagePicker('/tmp/ref.png');
    final client = ImageGenerationClient(
      DeliveryApi(
        (_, __, ___) async => {
          'success': true,
          'images': [pixel],
        },
      ),
    );
    final container = ProviderContainer(
      overrides: [
        authControllerProvider.overrideWith((_) => auth),
        imageGenerationControllerProvider.overrideWith(
          (_) => ImageGenerationController(client),
        ),
        providerKeyControllerProvider.overrideWith((_) => ImageKeys()),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ImageGenerationPage()),
      ),
    );
    await tester.ensureVisible(find.text('选择参考图'));
    await tester.tap(find.text('选择参考图'));
    await tester.pump();
    expect(find.byKey(const Key('referenceImageCard')), findsOneWidget);
    expect(find.text('用参考图生成'), findsOneWidget);

    auth.switchAccount('bob');
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('referenceImageCard')), findsNothing);
    expect(find.text('用参考图生成'), findsNothing);
    expect(find.text('选择参考图'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('画面描述和随机种子在无障碍树中有可读标签', (tester) async {
    final semantics = tester.ensureSemantics();
    try {
      final client = ImageGenerationClient(
        DeliveryApi(
          (_, __, ___) async => {
            'success': true,
            'images': [pixel],
          },
        ),
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            imageGenerationControllerProvider.overrideWith(
              (_) => ImageGenerationController(client),
            ),
            providerKeyControllerProvider.overrideWith((_) => ImageKeys()),
          ],
          child: const MaterialApp(home: ImageGenerationPage()),
        ),
      );
      await tester.pump();

      expect(
        tester.getSemantics(find.byKey(const Key('imagePrompt'))).label,
        contains('画面描述'),
      );
      expect(
        tester.getSemantics(find.byKey(const Key('imageSeed'))).label,
        contains('随机种子'),
      );
      expect(
        tester.getSemantics(find.byKey(const Key('imageNegativePrompt'))).label,
        contains('反向提示词'),
      );
      expect(find.text('推理步数'), findsWidgets);
      expect(find.text('49'), findsWidgets);
      expect(find.text('范围 20–49 · 推荐 49'), findsOneWidget);
      expect(find.text('引导系数'), findsWidgets);
      expect(find.text('7.5'), findsWidgets);
      expect(find.text('范围 1–20 · 推荐 7.5'), findsOneWidget);
      final steps = tester.getSemantics(
        find.byKey(const Key('imageStepsSlider')),
      );
      expect(steps.label, contains('推理步数'));
      expect(steps.value, contains('49'));
      final guidance = tester.getSemantics(
        find.byKey(const Key('imageGuidanceSlider')),
      );
      expect(guidance.label, contains('引导系数'));
      expect(guidance.value, contains('7.5'));
      expect(tester.takeException(), isNull);
    } finally {
      semantics.dispose();
    }
  });

  testWidgets('窄屏下引导系数滑块滚动后完整显示在生成按钮上方', (tester) async {
    // 360x640 覆盖用户真机的窄屏，验证底部固定生成按钮不会盖住引导系数滑块。
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final client = ImageGenerationClient(
      DeliveryApi((_, __, ___) async => {'success': true, 'images': []}),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          imageGenerationControllerProvider.overrideWith(
            (_) => ImageGenerationController(client),
          ),
          providerKeyControllerProvider.overrideWith((_) => ImageKeys()),
        ],
        child: const MaterialApp(home: ImageGenerationPage()),
      ),
    );

    await tester.ensureVisible(
      find.byKey(const Key('imageGuidanceSlider')),
    );
    await tester.pumpAndSettle();

    final slider = tester.getRect(
      find.byKey(const Key('imageGuidanceSlider')),
    );
    final button = tester.getRect(find.byKey(const Key('imageGenerate')));
    // 滑块底部不得越过生成按钮顶部，否则说明仍被遮挡。
    expect(slider.bottom, lessThanOrEqualTo(button.top));
    expect(tester.takeException(), isNull);
  });

  testWidgets('种子输入框过滤非数字字符', (tester) async {
    final client = ImageGenerationClient(
      DeliveryApi(
        (_, __, ___) async => {
          'success': true,
          'images': [pixel],
        },
      ),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          imageGenerationControllerProvider.overrideWith(
            (_) => ImageGenerationController(client),
          ),
          providerKeyControllerProvider.overrideWith((_) => ImageKeys()),
        ],
        child: const MaterialApp(home: ImageGenerationPage()),
      ),
    );
    await tester.ensureVisible(find.byKey(const Key('imageSeed')));
    await tester.enterText(find.byKey(const Key('imageSeed')), 'ab12cd');
    await tester.pump();
    final field = tester.widget<TextFormField>(
      find.byKey(const Key('imageSeed')),
    );
    expect(field.controller?.text, '12');
    expect(tester.takeException(), isNull);
  });

  testWidgets('缺少授权时在授权区提示并可直接去授权', (tester) async {
    tester.view.physicalSize = const Size(360, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final client = ImageGenerationClient(
      DeliveryApi((_, __, ___) async => {'success': true, 'images': []}),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          imageGenerationControllerProvider.overrideWith(
            (_) => ImageGenerationController(client),
          ),
          providerKeyControllerProvider.overrideWith((_) => NoImageKeys()),
        ],
        child: const MaterialApp(home: ImageGenerationPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('imagePrompt')), '山');
    await tester.drag(
      find.byKey(const Key('imageGenerationScroll')),
      const Offset(0, -2000),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('imageGenerate')));
    await tester.pumpAndSettle();

    expect(
      find.descendant(
        of: find.byKey(const Key('imageAuthorizationSection')),
        matching: find.text('请选择可用的 SiliconFlow 授权'),
      ),
      findsOneWidget,
    );
    expect(find.byKey(const Key('imageAuthorizationError')), findsOneWidget);
    expect(find.byKey(const Key('imageGoAuthorize')), findsOneWidget);

    await tester.tap(find.byKey(const Key('imageGoAuthorize')));
    await tester.pumpAndSettle();
    expect(find.text('Provider 授权'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test('推理步数超过后端上限时判为无效', () {
    expect(const ImageGenerationInput(prompt: '猫', steps: 49).valid, isTrue);
    expect(const ImageGenerationInput(prompt: '猫', steps: 50).valid, isFalse);
  });

  testWidgets('进入页面自动读取已持久化的生成授权', (tester) async {
    final api = DeliveryApi((path, method, body) async {
      if (path == '/api/v1/agent/apikeys') {
        return [
          {
            'token': 'verified-ref',
            'provider': 'siliconflow',
            'status': 'verified',
            'enabled': true,
            'expires_at': DateTime.now()
                .add(const Duration(hours: 1))
                .toIso8601String(),
          },
        ];
      }
      if (path == '/api/v1/agent/apikey/selection') {
        return {'token': 'verified-ref'};
      }
      fail('unexpected $path');
    });
    final client = ImageGenerationClient(
      DeliveryApi((_, __, ___) async => {'success': true, 'images': []}),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          imageGenerationControllerProvider.overrideWith(
            (_) => ImageGenerationController(client),
          ),
          providerKeyControllerProvider.overrideWith(
            (_) => ProviderKeyController(ProviderKeyClient(api)),
          ),
        ],
        child: const MaterialApp(home: ImageGenerationPage()),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.text('已选择 SiliconFlow 授权'), findsOneWidget);
    expect(find.text('尚未绑定可用的 SiliconFlow 授权，图片生成暂不可用。'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('生成失败时弹出错误提示', (tester) async {
    final client = ImageGenerationClient(
      DeliveryApi((_, __, ___) async {
        throw CloudAuthException('推理步数需小于等于 49（HTTP 422）', statusCode: 422);
      }),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          imageGenerationControllerProvider.overrideWith(
            (_) => ImageGenerationController(client),
          ),
          providerKeyControllerProvider.overrideWith((_) => ImageKeys()),
        ],
        child: const MaterialApp(home: ImageGenerationPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('imagePrompt')), '猫');
    await tester.ensureVisible(find.byKey(const Key('imageGenerate')));
    await tester.tap(find.byKey(const Key('imageGenerate')));
    await tester.pumpAndSettle();

    expect(
      find.widgetWithText(SnackBar, '推理步数需小于等于 49（HTTP 422）'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('尺寸和数量下拉有标题且选择后给出轻提示', (tester) async {
    tester.view.physicalSize = const Size(360, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final client = ImageGenerationClient(
      DeliveryApi((_, __, ___) async => {'success': true, 'images': []}),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          imageGenerationControllerProvider.overrideWith(
            (_) => ImageGenerationController(client),
          ),
          providerKeyControllerProvider.overrideWith((_) => ImageKeys()),
        ],
        child: const MaterialApp(home: ImageGenerationPage()),
      ),
    );

    expect(find.text('选择尺寸'), findsOneWidget);
    expect(find.text('选择图片数量'), findsOneWidget);

    await tester.ensureVisible(find.byKey(const Key('imageSizeDropdown')));
    await tester.tap(find.byKey(const Key('imageSizeDropdown')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('imageSize-768')));
    await tester.pumpAndSettle();
    expect(find.text('已选择尺寸 768 × 768'), findsOneWidget);

    await tester.ensureVisible(find.byKey(const Key('imageCountDropdown')));
    await tester.tap(find.byKey(const Key('imageCountDropdown')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('imageCount-2')));
    await tester.pumpAndSettle();
    expect(find.text('已选择生成 2 张'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('参考图模式下表单滚出屏幕后仍能提交图生图', (tester) async {
    // 回归 A129：表单位于 ListView 内，滚到生成按钮时可能被回收卸载，
    // 旧实现 form.currentState!.validate() 会抛空指针导致点击完全无反应。
    tester.view.physicalSize = const Size(360, 300);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    var calls = 0;
    FilePicker.platform = TestImagePicker('/tmp/ref.png');
    final container = ProviderContainer(
      overrides: [
        imageGenerationControllerProvider.overrideWith(
          (_) => ImageGenerationController(
            ImageGenerationClient(
              DeliveryApi((path, _, __) async {
                if (path == '/api/v1/kolors/image-to-image') calls++;
                return {
                  'success': true,
                  'images': [pixel],
                };
              }),
            ),
          ),
        ),
        providerKeyControllerProvider.overrideWith((_) => ImageKeys()),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ImageGenerationPage()),
      ),
    );
    final scrollable = find
        .descendant(
          of: find.byKey(const Key('imageGenerationScroll')),
          matching: find.byType(Scrollable),
        )
        .first;
    await tester.scrollUntilVisible(
      find.text('选择参考图'),
      200,
      scrollable: scrollable,
    );
    await tester.tap(find.text('选择参考图'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.byKey(const Key('imagePrompt')),
      200,
      scrollable: scrollable,
    );
    await tester.enterText(find.byKey(const Key('imagePrompt')), '一只猫');

    // 继续向下滚动，尽量让顶部 Form 被 ListView 回收。
    await tester.fling(scrollable, const Offset(0, -2000), 4000);
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('imageGenerate')));
    await tester.pump();

    expect(calls, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('画面描述为空时「生成图片」置灰，输入后恢复并请求', (tester) async {
    var calls = 0;
    final container = ProviderContainer(
      overrides: [
        imageGenerationControllerProvider.overrideWith(
          (_) => ImageGenerationController(
            ImageGenerationClient(
              DeliveryApi((_, __, ___) async {
                calls++;
                return {'task_id': 't1'};
              }),
            ),
          ),
        ),
        providerKeyControllerProvider.overrideWith((_) => ImageKeys()),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ImageGenerationPage()),
      ),
    );

    Opacity buttonOpacity() => tester.widget<Opacity>(
      find
          .ancestor(
            of: find.byKey(const Key('imageGenerate')),
            matching: find.byType(Opacity),
          )
          .first,
    );

    await tester.ensureVisible(find.byKey(const Key('imageGenerate')));
    expect(buttonOpacity().opacity, 0.5);
    await tester.enterText(find.byKey(const Key('imagePrompt')), '一只猫');
    await tester.pump();
    expect(buttonOpacity().opacity, 1);
    expect(calls, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('生成按钮随内容滚动，不再有固定底栏遮挡', (tester) async {
    tester.view.physicalSize = const Size(360, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final client = ImageGenerationClient(
      DeliveryApi((_, __, ___) async => {'success': true, 'images': []}),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          imageGenerationControllerProvider.overrideWith(
            (_) => ImageGenerationController(client),
          ),
          providerKeyControllerProvider.overrideWith((_) => ImageKeys()),
        ],
        child: const MaterialApp(home: ImageGenerationPage()),
      ),
    );

    // 生成按钮是滚动内容的一部分，不是固定底栏。
    expect(
      find.descendant(
        of: find.byKey(const Key('imageGenerationScroll')),
        matching: find.byKey(const Key('imageGenerate')),
      ),
      findsOneWidget,
    );
    // 页面没有全局 SafeArea 固定栏包住按钮（原先遮住说明文字）。
    expect(
      find.ancestor(
        of: find.byKey(const Key('imageGenerate')),
        matching: find.byType(SafeArea),
      ),
      findsNothing,
    );
  });

  testWidgets('两个滑块各自有标题、数值和分组，避免误认进度条', (tester) async {
    final client = ImageGenerationClient(
      DeliveryApi((_, __, ___) async => {'success': true, 'images': []}),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          imageGenerationControllerProvider.overrideWith(
            (_) => ImageGenerationController(client),
          ),
          providerKeyControllerProvider.overrideWith((_) => ImageKeys()),
        ],
        child: const MaterialApp(home: ImageGenerationPage()),
      ),
    );
    await tester.ensureVisible(find.byKey(const Key('imageStepsSlider')));
    await tester.pumpAndSettle();

    for (final key in ['imageStepsSlider', 'imageGuidanceSlider']) {
      final group = find
          .ancestor(
            of: find.byKey(Key(key)),
            matching: find.byType(Container),
          )
          .first;
      expect(
        find.descendant(of: group, matching: find.byType(Icon)),
        findsWidgets,
        reason: key,
      );
    }
    expect(find.text('推理步数'), findsWidgets);
    expect(find.text('引导系数'), findsWidgets);
  });

  testWidgets('结果卡提供放大、分享与重新生成入口', (tester) async {
    tester.view.physicalSize = const Size(360, 2000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final client = ImageGenerationClient(
      DeliveryApi(
        (_, __, ___) async => {
          'success': true,
          'images': [pixel],
        },
      ),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          imageGenerationControllerProvider.overrideWith(
            (_) => ImageGenerationController(client),
          ),
          providerKeyControllerProvider.overrideWith((_) => ImageKeys()),
        ],
        child: const MaterialApp(home: ImageGenerationPage()),
      ),
    );
    await tester.enterText(find.byKey(const Key('imagePrompt')), '山');
    await tester.ensureVisible(find.byKey(const Key('imageGenerate')));
    await tester.tap(find.byKey(const Key('imageGenerate')));
    await tester.pumpAndSettle();
    await scrollTo(tester, find.text('图片 1'));

    expect(find.byKey(const Key('imageSave-0')), findsOneWidget);
    expect(find.byKey(const Key('imageShare-0')), findsOneWidget);
    expect(find.byKey(const Key('imageRegenerate-0')), findsOneWidget);
    expect(find.byKey(const Key('imageZoom-0')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
