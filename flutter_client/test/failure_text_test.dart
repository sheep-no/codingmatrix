import 'dart:async';
import 'dart:io';

import 'package:codingmatrix_desktop/infrastructure/errors/failure_text.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('HTTP 状态映射为可读根因并保留状态码', () {
    expect(httpFailureText(404), '接口不存在或资源已被删除，请核对服务地址与版本（HTTP 404）');
    expect(httpFailureText(409), contains('任务状态冲突'));
    expect(httpFailureText(429), contains('请求过于频繁'));
    expect(httpFailureText(500), contains('模型服务未配置'));
    expect(httpFailureText(502), contains('上游服务不可用'));
    expect(httpFailureText(503), contains('服务暂不可用'));
    expect(httpFailureText(507), contains('磁盘空间不足'));
    expect(httpFailureText(413), contains('超过服务端限制'));
    expect(httpFailureText(415), contains('不支持该文件类型'));
    expect(httpFailureText(418), contains('HTTP 418'));
  });

  test('未知 5xx 与未知 4xx 使用不同兜底文案', () {
    expect(httpFailureReason(599), '服务端异常，请稍后重试');
    expect(httpFailureReason(418), '请求失败');
  });

  test('变更请求按状态码区分恢复提示，403 不再提示恢复任务', () {
    // A160：管理员权限拒绝提示管理员处理，不要求用户恢复任务。
    expect(
      mutationFailureText(403, '需要管理员权限'),
      '当前账号无管理员权限，请联系管理员调整（HTTP 403）',
    );
    expect(mutationFailureText(403, '需要管理员权限'), isNot(contains('恢复')));
    // 其他 403 原因保留后端原文，避免被管理员文案掩盖。
    expect(
      mutationFailureText(403, '无效的用户身份，请重新登录'),
      '无效的用户身份，请重新登录（HTTP 403）',
    );
    expect(mutationFailureText(403, null), '当前账号无管理员权限，请联系管理员调整（HTTP 403）');
    // 非法参数是确定性拒绝，保留原因且不带恢复话术。
    expect(mutationFailureText(422, '限制值必须为正整数'), '限制值必须为正整数（HTTP 422）');
    expect(mutationFailureText(422, '限制值必须为正整数'), isNot(contains('恢复')));
    // 服务端异常时结果未知，才提示确认任务状态。
    expect(mutationFailureText(500, '生成失败'), '生成失败（HTTP 500），请确认任务状态后手动恢复');
    expect(
      mutationFailureText(507, null),
      '服务器磁盘空间不足，请清理后重试（HTTP 507），请确认任务状态后手动恢复',
    );
  });

  test('错误体提取后端可操作原因', () {
    expect(
      serverFailureDetail('{"code":"INTERNAL_ERROR","message":"获取 Key 列表失败"}'),
      '获取 Key 列表失败',
    );
    expect(
      serverFailureDetail('{"detail":"磁盘空间不足（可用：0.78 GB）"}'),
      '磁盘空间不足（可用：0.78 GB）',
    );
    expect(serverFailureDetail('{"detail":[{"msg":"字段缺失"}]}'), isNull);
    // Plain text may echo secrets, so only the structured envelope is trusted.
    expect(serverFailureDetail('plain text failure'), isNull);
    expect(serverFailureDetail('<html>500</html>'), isNull);
    expect(serverFailureDetail('   '), isNull);
    expect(serverFailureDetail('{"message":"  "}'), isNull);
  });

  test('字典 detail 与 Python repr 只保留可读 message', () {
    expect(
      serverFailureDetail(
        '{"detail":{"code":"storage_unavailable",'
        '"message":"Key 存储服务暂不可用，请稍后重试"}}',
      ),
      'Key 存储服务暂不可用，请稍后重试',
    );
    expect(
      serverFailureDetail(
        "{\"code\":\"SERVICE_UNAVAILABLE\",\"message\":"
        "\"{'code': 'storage_unavailable', "
        "'message': 'Key 存储服务暂不可用，请稍后重试'}\"}",
      ),
      'Key 存储服务暂不可用，请稍后重试',
    );
  });

  test('超长错误体被截断，避免撑破单行文案', () {
    final detail = serverFailureDetail('{"message":"${'x' * 500}"}');
    expect(detail, isNotNull);
    expect(detail!.length, 201);
    expect(detail.endsWith('…'), isTrue);
  });

  test('流式失败区分解压、超时、断网与格式错误', () {
    expect(
      streamFailureText(const FormatException('Filter error, bad data')),
      contains('响应解压失败'),
    );
    expect(streamFailureText(TimeoutException('slow')), contains('响应超时'));
    expect(
      streamFailureText(const SocketException('connection lost')),
      contains('网络连接中断'),
    );
    expect(
      streamFailureText(const FormatException('事件格式无效')),
      contains('响应内容格式异常'),
    );
    expect(streamFailureText(StateError('boom')), contains('boom'));
  });
}
