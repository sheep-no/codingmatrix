// ignore_for_file: curly_braces_in_flow_control_structures
import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../domain/models/image_generation.dart';
import '../domain/models/provider_key.dart';
import '../infrastructure/image/image_generation_client.dart';
import '../infrastructure/auth/cloud_auth_client.dart';
import 'auth_controller.dart';

class ImageGenerationState {
  const ImageGenerationState({
    this.busy = false,
    this.cached = false,
    this.images = const [],
    this.error,
    this.saving,
  });
  final bool busy, cached;
  final List<GeneratedImage> images;
  final String? error;
  final int? saving;

  bool get needsAuthorization =>
      error == ImageGenerationController.authorizationError;
}

class ImageGenerationController extends StateNotifier<ImageGenerationState> {
  ImageGenerationController(this.client) : super(const ImageGenerationState());
  static const authorizationError = '请选择可用的 SiliconFlow 授权';
  final ImageGenerationClient client;
  int _operation = 0;
  bool _active(int op) => mounted && op == _operation;

  // Keeps the provider's own reason (expired key, upstream 502, dropped
  // connection) instead of collapsing every failure into one opaque sentence.
  String _requestFailure(Object error, {required String fallback}) {
    if (error is CloudAuthException) {
      return error.statusCode == 401
          ? authorizationError
          : _withContext(fallback, error.message);
    }
    if (error is TimeoutException) return '$fallback：请求超时，请稍后重试';
    if (error is SocketException) return '$fallback：网络连接中断，请检查网络后重试';
    return _withContext(fallback, error.toString());
  }

  String _withContext(String fallback, String reason) {
    final text = reason
        .replaceFirst(
          RegExp(r'^(Bad state|StateError|Exception|FormatException):\s*'),
          '',
        )
        .trim();
    if (text.isEmpty || text == fallback) return fallback;
    return '$fallback：$text';
  }

  void reportAuthorizationError() {
    if (!mounted) return;
    state = const ImageGenerationState(error: authorizationError);
  }

  // Kolors only accepts SiliconFlow credentials, so a missing, unusable or
  // foreign key is reported instead of silently ignoring the tap or sending
  // another provider's token to Kolors. Returns the accepted key.
  ProviderKeySummary? _usableKey(ProviderKeySummary? key) {
    if (key != null && key.isUsable && key.provider == 'siliconflow') {
      return key;
    }
    state = const ImageGenerationState(error: authorizationError);
    return null;
  }

  Future<void> generate(
    ImageGenerationInput input,
    ProviderKeySummary? key,
  ) async {
    if (!mounted || state.busy) return;
    if (!input.valid) {
      state = const ImageGenerationState(error: '请填写有效参数并选择可用的 SiliconFlow 授权');
      return;
    }
    final usableKey = _usableKey(key);
    if (usableKey == null) return;
    final op = ++_operation;
    state = const ImageGenerationState(busy: true);
    try {
      final result = await client
          .generate(input, usableKey.token)
          .timeout(const Duration(minutes: 3));
      if (!_active(op)) return;
      state = ImageGenerationState(
        busy: true,
        cached: result.cached,
        images: result.sources.map((s) => GeneratedImage(source: s)).toList(),
      );
      for (var i = 0; i < result.sources.length; i++) {
        await _read(i, op);
        if (!_active(op)) return;
      }
      state = ImageGenerationState(images: state.images, cached: result.cached);
    } catch (error) {
      if (_active(op)) {
        final unauthorized =
            error is CloudAuthException && error.statusCode == 401;
        state = ImageGenerationState(
          error: unauthorized
              ? authorizationError
              : error is CloudAuthException
              ? error.message
              : '生成请求失败或结果未知，请确认后手动提交',
        );
      }
    }
  }

  Future<void> shortcut(
    String mode,
    String prompt,
    String style,
    ProviderKeySummary? key,
  ) async {
    if (!mounted || state.busy) return;
    final usableKey = _usableKey(key);
    if (usableKey == null) return;
    final op = ++_operation;
    state = const ImageGenerationState(busy: true);
    try {
      final result = await client.shortcut(
        mode,
        prompt,
        style,
        usableKey.token,
      );
      if (!_active(op)) return;
      state = ImageGenerationState(
        busy: true,
        images: result.sources.map((s) => GeneratedImage(source: s)).toList(),
      );
      for (var i = 0; i < result.sources.length; i++) await _read(i, op);
      if (_active(op)) state = ImageGenerationState(images: state.images);
    } catch (error) {
      if (_active(op)) {
        state = ImageGenerationState(
          error: _requestFailure(error, fallback: '快捷图片生成失败'),
        );
      }
    }
  }

  Future<void> _read(int index, int op) async {
    final image = state.images[index];
    GeneratedImage updated;
    try {
      updated = GeneratedImage(
        source: image.source,
        bytes: await client
            .read(image.source)
            .timeout(const Duration(seconds: 30)),
      );
    } catch (_) {
      updated = GeneratedImage(source: image.source, error: '图片读取失败，可重新加载');
    }
    if (!_active(op)) return;
    final images = [...state.images]..[index] = updated;
    state = ImageGenerationState(
      images: images,
      busy: state.busy,
      cached: state.cached,
    );
  }

  Future<void> imageToImage(
    String imagePath,
    String prompt,
    ProviderKeySummary? key,
  ) async {
    if (!mounted || state.busy) return;
    if (prompt.trim().isEmpty) {
      state = const ImageGenerationState(error: '请输入画面描述');
      return;
    }
    final usableKey = _usableKey(key);
    if (usableKey == null) return;
    final op = ++_operation;
    state = const ImageGenerationState(busy: true);
    try {
      final result = await client.imageToImage(
        imagePath: imagePath,
        prompt: prompt,
        token: usableKey.token,
      );
      if (!_active(op)) return;
      state = ImageGenerationState(
        busy: true,
        cached: result.cached,
        images: result.sources.map((s) => GeneratedImage(source: s)).toList(),
      );
      for (var i = 0; i < result.sources.length; i++) await _read(i, op);
      if (_active(op))
        state = ImageGenerationState(
          images: state.images,
          cached: result.cached,
        );
    } catch (error) {
      if (_active(op)) {
        state = ImageGenerationState(
          error: _requestFailure(error, fallback: '图生图失败'),
        );
      }
    }
  }

  Future<void> inpaint(
    String imagePath,
    String maskPath,
    String prompt,
    ProviderKeySummary? key,
  ) async {
    if (!mounted || state.busy) return;
    if (prompt.trim().isEmpty) {
      state = const ImageGenerationState(error: '请输入画面描述');
      return;
    }
    final usableKey = _usableKey(key);
    if (usableKey == null) return;
    final op = ++_operation;
    state = const ImageGenerationState(busy: true);
    try {
      final result = await client.inpaint(
        imagePath: imagePath,
        maskPath: maskPath,
        prompt: prompt,
        token: usableKey.token,
      );
      if (!_active(op)) return;
      state = ImageGenerationState(
        busy: true,
        cached: result.cached,
        images: result.sources.map((s) => GeneratedImage(source: s)).toList(),
      );
      for (var i = 0; i < result.sources.length; i++) await _read(i, op);
      if (_active(op))
        state = ImageGenerationState(
          images: state.images,
          cached: result.cached,
        );
    } catch (error) {
      if (_active(op)) {
        state = ImageGenerationState(
          error: _requestFailure(error, fallback: '局部重绘失败'),
        );
      }
    }
  }

  Future<void> reload(int index) async {
    if (!mounted || state.busy || state.saving != null) return;
    if (index < 0 || index >= state.images.length) return;
    final op = ++_operation;
    state = ImageGenerationState(
      images: state.images,
      cached: state.cached,
      busy: true,
    );
    await _read(index, op);
    if (_active(op)) {
      state = ImageGenerationState(images: state.images, cached: state.cached);
    }
  }

  Future<void> save(int index) async {
    if (!mounted || state.busy || state.saving != null) return;
    if (index < 0 || index >= state.images.length) return;
    final image = state.images[index];
    if (image.bytes == null) return;
    final op = _operation;
    state = ImageGenerationState(
      images: state.images,
      cached: state.cached,
      saving: index,
    );
    try {
      final path = await client.save(image.bytes!, () => _active(op));
      if (!_active(op)) return;
      state = ImageGenerationState(
        cached: state.cached,
        images: [...state.images]
          ..[index] = GeneratedImage(
            source: image.source,
            bytes: image.bytes,
            savedPath: path,
          ),
      );
    } catch (_) {
      if (_active(op)) {
        state = ImageGenerationState(
          images: state.images,
          cached: state.cached,
          error: '保存失败，图片预览已保留',
        );
      }
    }
  }
}

final imageGenerationControllerProvider =
    StateNotifierProvider.autoDispose<
      ImageGenerationController,
      ImageGenerationState
    >((ref) {
      ref.watch(
        authControllerProvider.select((s) => s.session?.accessTokenRef),
      );
      ref.watch(apiBaseUrlProvider);
      return ImageGenerationController(
        ImageGenerationClient(ref.watch(authenticatedClientProvider)),
      );
    });
