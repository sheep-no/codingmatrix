import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../domain/models/provider_key.dart';
import '../infrastructure/auth/cloud_auth_client.dart';
import '../infrastructure/provider/provider_key_client.dart';
import 'auth_controller.dart';

class ProviderKeyState {
  const ProviderKeyState({
    this.items = const [],
    this.loading = false,
    this.error,
    this.selectedToken,
    this.testingToken,
    this.togglingToken,
  });
  final String? selectedToken;
  ProviderKeySummary? get selected {
    for (final item in items) {
      if (item.token == selectedToken && item.isUsable) return item;
    }
    return null;
  }

  final List<ProviderKeySummary> items;
  final bool loading;
  final String? error;
  final String? testingToken;
  final String? togglingToken;
  ProviderKeyState copyWith({
    List<ProviderKeySummary>? items,
    bool? loading,
    String? error,
    bool clearError = false,
    String? selectedToken,
    bool clearSelection = false,
    String? testingToken,
    bool clearTestingToken = false,
    String? togglingToken,
    bool clearTogglingToken = false,
  }) => ProviderKeyState(
    items: items ?? this.items,
    loading: loading ?? this.loading,
    error: clearError ? null : (error ?? this.error),
    selectedToken: clearSelection
        ? null
        : (selectedToken ?? this.selectedToken),
    testingToken: clearTestingToken
        ? null
        : (testingToken ?? this.testingToken),
    togglingToken: clearTogglingToken
        ? null
        : (togglingToken ?? this.togglingToken),
  );
}

class ProviderKeyController extends StateNotifier<ProviderKeyState> {
  ProviderKeyController(this.client) : super(const ProviderKeyState());
  final ProviderKeyClient client;
  Future<void> select(ProviderKeySummary item) async {
    if (!item.isUsable || state.loading) return;
    final previous = state.selectedToken;
    state = state.copyWith(selectedToken: item.token, clearError: true);
    try {
      await client.select(item.token);
    } catch (error) {
      if (!mounted) return;
      state = state.copyWith(
        selectedToken: previous,
        clearSelection: previous == null,
        error: _failureText('保存生成授权失败', error, '，请重试'),
      );
    }
  }

  @override
  set state(ProviderKeyState value) {
    if (mounted) super.state = value;
  }

  Future<void> load() async {
    if (!mounted) return;
    state = state.copyWith(loading: true, clearError: true);
    try {
      final items = await client.list();
      var selected = state.selectedToken;
      try {
        selected = await client.selectedToken();
      } catch (_) {
        // 读取选择失败时保留本地选择，仅让 Key 列表正常展示。
      }
      final persisted =
          selected != null &&
          items.any((item) => item.token == selected && item.isUsable);
      state = state.copyWith(
        items: items,
        loading: false,
        selectedToken: persisted ? selected : null,
        clearSelection: !persisted,
        clearTestingToken: true,
        clearTogglingToken: true,
      );
    } catch (error) {
      if (!mounted) return;
      state = state.copyWith(
        loading: false,
        error: _failureText('Provider 配置加载失败', error, '，请重试'),
        clearTestingToken: true,
        clearTogglingToken: true,
      );
    }
  }

  Future<bool> add({
    required String key,
    required String provider,
    String remark = '',
  }) async {
    state = state.copyWith(loading: true, clearError: true);
    try {
      await client.submit(key: key, provider: provider, remark: remark);
      await load();
      return true;
    } catch (error) {
      if (!mounted) return false;
      state = state.copyWith(
        loading: false,
        error: _failureText('Provider Key 提交失败', error, '，请检查输入后重试'),
      );
      return false;
    }
  }

  Future<bool> toggle(ProviderKeySummary item) async {
    if (state.loading) return false;
    state = state.copyWith(
      loading: true,
      clearError: true,
      togglingToken: item.token,
    );
    try {
      await client.setEnabled(item.token, !item.enabled);
      await load();
      return state.error == null;
    } catch (error) {
      if (!mounted) return false;
      state = state.copyWith(
        loading: false,
        error: _failureText('更新 Provider 状态失败', error, '，请重试'),
        clearTogglingToken: true,
      );
      return false;
    }
  }

  Future<bool> test(ProviderKeySummary item) async {
    if (state.loading) return false;
    state = state.copyWith(
      loading: true,
      clearError: true,
      testingToken: item.token,
    );
    try {
      await client.test(item.token);
      await load();
      return state.error == null;
    } catch (error) {
      if (!mounted) return false;
      state = state.copyWith(
        loading: false,
        error: _failureText('Provider Key 测试失败', error, '，请重试'),
        clearTestingToken: true,
      );
      return false;
    }
  }

  Future<void> remove(ProviderKeySummary item) async {
    if (state.loading) return;
    state = state.copyWith(loading: true, clearError: true);
    try {
      await client.delete(item.token);
      await load();
    } catch (error) {
      if (!mounted) return;
      state = state.copyWith(
        loading: false,
        error: _failureText('删除 Provider Key 失败', error, '，请重试'),
      );
    }
  }

  // A transport failure already carries a readable cause ("获取 Key 列表失败",
  // "登录已失效"); keep it so the page can name the real problem. Other errors
  // fall back to the original wording.
  String _failureText(String prefix, Object error, String fallback) {
    if (error is CloudAuthException) {
      final message = error.message.trim();
      if (message.isNotEmpty) return '$prefix：$message';
    }
    return '$prefix$fallback';
  }
}

final providerKeyControllerProvider =
    StateNotifierProvider<ProviderKeyController, ProviderKeyState>((ref) {
      ref.watch(
        authControllerProvider.select((value) => value.session?.accessTokenRef),
      );
      return ProviderKeyController(
        ProviderKeyClient(ref.watch(authenticatedClientProvider)),
      );
    });
