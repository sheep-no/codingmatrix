import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../infrastructure/auth/cloud_auth_client.dart';
import '../infrastructure/model/model_client.dart';
import 'auth_controller.dart';

/// Whether the signed-in account has any model service the server can route to.
///
/// The server aggregates the platform default channel and the account's own
/// channels (dynamic providers + provider keys), because only the server knows
/// whether the default channel is configured. `known` stays false when the
/// probe fails, so a network problem never becomes "model service missing".
class ModelServiceStatus {
  const ModelServiceStatus({
    required this.configured,
    required this.known,
    this.storageUnavailable = false,
    this.defaultChannelAvailable = false,
    this.defaultChannelName = '',
    this.usableKeys = 0,
    this.invalidKeys = 0,
    this.dynamicProviders = 0,
  });

  /// 默认通道或账号通道至少有一个可用。
  final bool configured;
  final bool known;

  /// The provider key store (Redis) answered 503. The account may well be
  /// configured, so the UI must surface a storage outage instead of claiming
  /// the account has no provider.
  final bool storageUnavailable;

  /// 平台默认通道（SiliconFlow）是否可用，及其展示名称。
  final bool defaultChannelAvailable;
  final String defaultChannelName;

  /// 账号下可用 / 失效的 Provider Key 数量。
  final int usableKeys;
  final int invalidKeys;

  /// 账号下启用的动态供应商数量。
  final int dynamicProviders;
}

final modelServiceStatusProvider =
    FutureProvider.autoDispose<ModelServiceStatus>((ref) async {
      ref.watch(
        authControllerProvider.select((auth) => auth.session?.accessTokenRef),
      );
      final api = ref.watch(authenticatedClientProvider);
      try {
        final snapshot = await ModelClient(api).serviceStatus();
        return ModelServiceStatus(
          configured: snapshot.configured,
          known: true,
          defaultChannelAvailable: snapshot.defaultChannelAvailable,
          defaultChannelName: snapshot.defaultChannelName,
          usableKeys: snapshot.usableKeys,
          invalidKeys: snapshot.invalidKeys,
          dynamicProviders: snapshot.dynamicProviders,
        );
      } on CloudAuthException catch (error) {
        // A 503 means the key store is down, so we cannot tell whether the
        // account is configured. Report a storage outage rather than a
        // missing provider.
        return ModelServiceStatus(
          configured: false,
          known: false,
          storageUnavailable: error.statusCode == 503,
        );
      } catch (_) {
        // An unreachable probe must not be reported as a missing provider.
        return const ModelServiceStatus(configured: false, known: false);
      }
    });
