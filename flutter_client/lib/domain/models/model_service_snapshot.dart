/// 服务端汇总的模型服务可用性快照。
///
/// 默认通道（平台 SiliconFlow Key）是否可用只有服务端知道，客户端据此
/// 展示「当前使用默认通道」而不是误报「未配置模型服务」。
class ModelServiceSnapshot {
  const ModelServiceSnapshot({
    required this.configured,
    required this.defaultChannelAvailable,
    required this.defaultChannelName,
    required this.usableKeys,
    required this.invalidKeys,
    required this.dynamicProviders,
  });

  /// 默认通道或账号通道至少有一个可用。
  final bool configured;
  final bool defaultChannelAvailable;
  final String defaultChannelName;
  final int usableKeys;
  final int invalidKeys;
  final int dynamicProviders;

  factory ModelServiceSnapshot.fromJson(Map<String, dynamic> json) {
    final defaultChannel = Map<String, dynamic>.from(
      json['default_channel'] as Map? ?? const {},
    );
    final userChannels = Map<String, dynamic>.from(
      json['user_channels'] as Map? ?? const {},
    );
    return ModelServiceSnapshot(
      configured: json['configured'] == true,
      defaultChannelAvailable: defaultChannel['available'] == true,
      defaultChannelName: '${defaultChannel['model_name'] ?? ''}',
      usableKeys: (userChannels['usable_keys'] as num?)?.toInt() ?? 0,
      invalidKeys: (userChannels['invalid_keys'] as num?)?.toInt() ?? 0,
      dynamicProviders:
          (userChannels['dynamic_providers'] as num?)?.toInt() ?? 0,
    );
  }
}
