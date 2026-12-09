import 'package:flutter_test/flutter_test.dart';

import 'package:codingmatrix_desktop/utils/server_time.dart';

void main() {
  test('无时区后缀的服务器时间按 UTC 解析后再转设备本地时区', () {
    final parsed = parseServerTime('2026-11-27T00:20:23.307076');
    expect(parsed, isNotNull);
    // 后端返回的是 UTC 墙上时间，补 Z 再 toLocal 后，转回 UTC 应与原值一致；
    // 若误当成设备本地时间，非 UTC 时区下这里会偏移。
    expect(
      parsed!.toUtc(),
      DateTime.utc(2026, 11, 27, 0, 20, 23, 307, 76),
    );
  });

  test('无时区与带 Z 的时间解析为同一时刻', () {
    expect(
      parseServerTime('2026-11-27T00:20:23'),
      parseServerTime('2026-11-27T00:20:23Z'),
    );
  });

  test('带偏移量的时间按偏移量解析', () {
    expect(
      parseServerTime('2026-11-27T08:20:23+08:00'),
      parseServerTime('2026-11-27T00:20:23Z'),
    );
  });

  test('空值返回 null', () {
    expect(parseServerTime(null), isNull);
    expect(parseServerTime(''), isNull);
    expect(parseServerTime('   '), isNull);
  });
}
