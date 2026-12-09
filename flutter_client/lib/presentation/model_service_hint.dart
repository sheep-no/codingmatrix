import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../application/model_service_controller.dart';
import 'provider_settings_page.dart';

/// Server failures that surface when no provider can answer the request.
///
/// The backend currently collapses every provider error into a generic 500, so
/// the client pairs this text check with a provider probe before claiming the
/// account is unconfigured.
bool isModelServiceFailure(String? error) {
  if (error == null) return false;
  final text = error.toLowerCase();
  return text.contains('服务内部错误') ||
      text.contains('ai 回复生成失败') ||
      text.contains('ai 服务暂时不可用') ||
      text.contains('服务暂时不可用') ||
      text.contains('all providers failed') ||
      text.contains('is not configured') ||
      text.contains('http 500');
}

/// Renders the original error, or a configuration guide when the account has
/// no enabled provider and the error looks like a provider outage.
class ModelServiceHint extends ConsumerWidget {
  const ModelServiceHint({
    required this.error,
    this.code,
    this.retryable = false,
    this.onRetry,
    super.key,
  });

  final String error;
  final String? code;
  final bool retryable;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!isModelServiceFailure(error)) {
      return _RawError(
        error: error,
        code: code,
        retryable: retryable,
        onRetry: onRetry,
      );
    }
    final status = ref.watch(modelServiceStatusProvider);
    return status.maybeWhen(
      data: (value) {
        if (value.storageUnavailable) {
          return _StorageUnavailable(
            onRetry: () => ref.invalidate(modelServiceStatusProvider),
          );
        }
        if (value.known && !value.configured) {
          return const _Guide();
        }
        return _RawError(
          error: error,
          code: code,
          retryable: retryable,
          onRetry: onRetry,
        );
      },
      orElse: () => _RawError(
        error: error,
        code: code,
        retryable: retryable,
        onRetry: onRetry,
      ),
    );
  }
}

/// Shown when the provider key store is down (HTTP 503). The account may be
/// configured, so this must not look like "no provider" — it is a transient
/// storage outage the user can retry.
class _StorageUnavailable extends StatelessWidget {
  const _StorageUnavailable({required this.onRetry});

  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      color: theme.colorScheme.errorContainer,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Key 存储服务暂不可用',
              style: theme.textTheme.titleSmall?.copyWith(
                color: theme.colorScheme.onErrorContainer,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              'Provider 授权存储（Redis）暂时无法连接，请稍后重试；已保存的 Key 不会丢失。',
              style: TextStyle(color: theme.colorScheme.onErrorContainer),
            ),
            const SizedBox(height: 8),
            TextButton(
              key: const Key('modelServiceStorageRetryButton'),
              onPressed: onRetry,
              child: const Text('重新检测'),
            ),
          ],
        ),
      ),
    );
  }
}

class _Guide extends ConsumerWidget {
  const _Guide();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    return Card(
      color: theme.colorScheme.errorContainer,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '未配置模型服务',
              style: theme.textTheme.titleSmall?.copyWith(
                color: theme.colorScheme.onErrorContainer,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              '当前账号还没有可用的模型服务授权。聊天、Agent 工作台与 GirlAI 需要模型服务，'
              '请先添加 Provider API Key 或动态供应商后重试。',
              style: TextStyle(color: theme.colorScheme.onErrorContainer),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: [
                FilledButton(
                  key: const Key('modelServiceConfigureButton'),
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => const ProviderSettingsPage(),
                    ),
                  ),
                  child: const Text('前往 Provider 授权'),
                ),
                TextButton(
                  key: const Key('modelServiceRefreshButton'),
                  onPressed: () => ref.invalidate(modelServiceStatusProvider),
                  child: const Text('重新检测'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _RawError extends StatelessWidget {
  const _RawError({
    required this.error,
    this.code,
    this.retryable = false,
    this.onRetry,
  });

  final String error;
  final String? code;
  final bool retryable;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final foreground = colors.onErrorContainer;
    final needsAuthorization = code == 'provider_auth_failed';
    return Card(
      color: colors.errorContainer,
      // A generic Card in this dark theme can pick up a tinted outline that
      // reads as green next to the red error text. Draw an explicit error
      // border so failure blocks are unmistakably red.
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: colors.error.withValues(alpha: 0.7)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(error, style: TextStyle(color: foreground)),
            if (code != null) ...[
              const SizedBox(height: 4),
              SelectableText(
                '错误码：$code',
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(color: foreground),
              ),
            ],
            if (needsAuthorization || (retryable && onRetry != null)) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                children: [
                  if (needsAuthorization)
                    FilledButton(
                      key: const Key('modelServiceAuthorizeButton'),
                      onPressed: () => Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => const ProviderSettingsPage(),
                        ),
                      ),
                      child: const Text('前往 Provider 授权'),
                    ),
                  if (retryable && onRetry != null)
                    TextButton(
                      key: const Key('chatRetryButton'),
                      onPressed: onRetry,
                      child: const Text('重试'),
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}
