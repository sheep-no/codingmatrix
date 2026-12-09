import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;

import '../domain/models/auth_session.dart';
import '../infrastructure/auth/cloud_auth_client.dart';
import '../infrastructure/auth/credential_store.dart';
import '../infrastructure/auth/authenticated_client.dart';

class AuthState {
  const AuthState({
    this.session,
    this.errorMessage,
    this.isLoading = false,
    this.isRestoring = false,
    this.offline = false,
  });

  final AuthSession? session;
  final String? errorMessage;
  final bool isLoading;
  final bool isRestoring;

  /// The saved session is still valid locally, but the last refresh could not
  /// reach the server. The app stays usable and retries in the background.
  final bool offline;

  bool get isAuthenticated => session != null;

  AuthState copyWith({
    AuthSession? session,
    String? errorMessage,
    bool? isLoading,
    bool? isRestoring,
    bool? offline,
    bool clearSession = false,
    bool clearError = false,
  }) {
    return AuthState(
      session: clearSession ? null : (session ?? this.session),
      errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
      isLoading: isLoading ?? this.isLoading,
      isRestoring: isRestoring ?? this.isRestoring,
      offline: offline ?? this.offline,
    );
  }
}

class AuthController extends StateNotifier<AuthState> {
  AuthController(
    this._client,
    CredentialStore store, {
    AuthSession? session,
    this.onBaseUrlChanged,
    Duration retryInterval = const Duration(seconds: 5),
  })
    : _retryInterval = retryInterval,
      super(AuthState(session: session)) {
    _client.onSessionChanged = (session) {
      if (mounted) {
        // 会话在用户不知情时被清空（如刷新失败被踢回登录页）时给出明确提示，
        // 避免用户只看到一个空密码框而误以为自己没保存。
        final expired = session == null && state.session != null;
        state = AuthState(
          session: session,
          errorMessage: expired ? '登录已过期，请重新登录' : null,
          isLoading: state.isLoading,
          isRestoring: state.isRestoring,
        );
      }
    };
  }

  final CloudAuthClient _client;
  final void Function(String baseUrl)? onBaseUrlChanged;
  int _operation = 0;
  Timer? _retryTimer;
  bool _retrying = false;

  /// How long to wait between background refresh attempts while offline.
  final Duration _retryInterval;

  void _publishBaseUrl() {
    onBaseUrlChanged?.call(_client.baseUrl);
  }

  Future<void> restore() async {
    final operation = ++_operation;
    state = const AuthState(isLoading: true, isRestoring: true);
    try {
      final session = await _client.restore();
      if (mounted && operation == _operation) {
        _stopRetry();
        _publishBaseUrl();
        state = AuthState(session: session);
      }
    } on SecureStorageUnavailableException {
      if (mounted && operation == _operation) {
        state = const AuthState(errorMessage: secureStorageUnavailableMessage);
      }
    } on CloudAuthException catch (error) {
      if (!mounted || operation != _operation) return;
      // The client keeps the saved session when the failure is transient, so an
      // offline cold start can enter the app instead of bouncing to login.
      final saved = _client.session;
      if (error.transient && saved != null) {
        _publishBaseUrl();
        state = AuthState(session: saved, offline: true);
        _startRetry();
      } else {
        state = AuthState(
          errorMessage: error.network ? '网络不可用，请检查网络后重试' : '会话恢复失败，请重新登录',
        );
      }
    } catch (_) {
      if (mounted && operation == _operation) {
        state = const AuthState(errorMessage: '会话恢复失败，请重新登录');
      }
    }
  }

  void _startRetry() {
    _retryTimer?.cancel();
    _retryTimer = Timer.periodic(_retryInterval, (_) => _retryRefresh());
  }

  void _stopRetry() {
    _retryTimer?.cancel();
    _retryTimer = null;
  }

  Future<void> _retryRefresh() async {
    if (_retrying || !mounted || _client.session == null) return;
    _retrying = true;
    try {
      await _client.refresh();
      if (!mounted) return;
      _stopRetry();
      _publishBaseUrl();
      state = AuthState(session: _client.session);
    } on CloudAuthException catch (error) {
      if (!mounted) return;
      if (error.transient) {
        if (!state.offline) state = state.copyWith(offline: true);
        return;
      }
      _stopRetry();
      state = const AuthState(errorMessage: '登录已过期，请重新登录');
    } catch (_) {
      // Keep retrying; the next tick may succeed.
    } finally {
      _retrying = false;
    }
  }

  Future<void> login({
    required String email,
    required String password,
    String? serviceUrl,
  }) async {
    if (state.isLoading) return;
    _stopRetry();
    final operation = ++_operation;
    state = state.copyWith(isLoading: true, clearError: true);
    try {
      final session = await _client.login(
        email: email,
        password: password,
        serviceUrl: serviceUrl,
      );
      if (mounted && operation == _operation) {
        _publishBaseUrl();
        state = AuthState(session: session);
      }
    } on CloudAuthException catch (error) {
      if (mounted && operation == _operation) {
        state = AuthState(
          errorMessage: error.secureStorage
              ? secureStorageUnavailableMessage
              : error.message,
        );
      }
    } catch (_) {
      if (mounted && operation == _operation) {
        state = const AuthState(errorMessage: '登录失败，请检查网络连接后重试');
      }
    }
  }

  /// 用户开始编辑凭据时清除上一轮的错误提示（如「会话恢复失败，请重新登录」），
  /// 避免红字一直留到下一次登录成功才消失。
  void clearError() {
    if (state.errorMessage == null) return;
    state = state.copyWith(clearError: true);
  }

  Future<void> logout() async {
    _stopRetry();
    final operation = ++_operation;
    state = const AuthState(isLoading: true);
    try {
      await _client.logout(revokeRemote: true);
      if (mounted && operation == _operation) state = const AuthState();
    } on SecureStorageUnavailableException {
      // The in-memory session is already cleared; only the stored copy is left.
      if (mounted && operation == _operation) {
        state = const AuthState(errorMessage: '本机安全存储不可用，本地凭据未能清除，请手动处理后重试退出');
      }
    } catch (_) {
      if (mounted && operation == _operation) {
        state = const AuthState(
          errorMessage: '本地安全凭据清除失败，请重试退出',
          isLoading: false,
        );
      }
    }
  }

  @override
  void dispose() {
    _stopRetry();
    _operation++;
    _client.onSessionChanged = null;
    _client.detach();
    super.dispose();
  }
}

final credentialStoreProvider = Provider<CredentialStore>((ref) {
  return CredentialStore(storage: const DeviceSessionStorage());
});

final httpClientProvider = Provider<http.Client>((ref) {
  final client = http.Client();
  ref.onDispose(client.close);
  return client;
});

final apiBaseUrlProvider = StateProvider<String>((ref) {
  return 'http://127.0.0.1:8080';
});

final cloudAuthClientProvider = Provider<CloudAuthClient>((ref) {
  return CloudAuthClient(
    baseUrl: ref.read(apiBaseUrlProvider),
    httpClient: ref.watch(httpClientProvider),
    credentialStore: ref.watch(credentialStoreProvider),
  );
});

final authControllerProvider = StateNotifierProvider<AuthController, AuthState>(
  (ref) {
    final controller = AuthController(
      ref.watch(cloudAuthClientProvider),
      ref.watch(credentialStoreProvider),
      onBaseUrlChanged: (baseUrl) {
        ref.read(apiBaseUrlProvider.notifier).state = baseUrl;
      },
    );
    controller.restore();
    return controller;
  },
);

final authenticatedClientProvider = Provider<AuthenticatedClient>((ref) {
  return AuthenticatedClient(
    ref.watch(cloudAuthClientProvider),
    ref.watch(httpClientProvider),
  );
});
