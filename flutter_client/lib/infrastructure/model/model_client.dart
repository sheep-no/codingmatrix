import '../../domain/models/model_info.dart';
import '../../domain/models/model_service_snapshot.dart';
import '../auth/authenticated_client.dart';

class ModelClient {
  ModelClient(this.api);
  final AuthenticatedClient api;
  Future<List<ModelInfo>> list() async {
    final data = await api.requestJson('/api/v1/models/');
    return [
      for (final item in (data as Map)['models'] as List)
        ModelInfo.fromJson(Map<String, dynamic>.from(item)),
    ];
  }

  Future<void> switchDefault(String modelId) async {
    await api.requestJson(
      '/api/v2/models/default',
      method: 'POST',
      body: {'model_id': modelId},
    );
  }

  /// 读取服务端汇总的模型服务可用性（默认通道 + 账号通道）。
  Future<ModelServiceSnapshot> serviceStatus() async {
    final data = await api.requestJson('/api/v1/models/service-status');
    return ModelServiceSnapshot.fromJson(
      Map<String, dynamic>.from(data as Map),
    );
  }
}
