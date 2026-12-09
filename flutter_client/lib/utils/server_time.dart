/// 后端时间戳统一解析为设备本地时间。
///
/// 后端把 UTC 时间以「无时区后缀」的 ISO 字符串返回（如
/// `2026-11-27T00:20:23.307076`）。`DateTime.tryParse` 会把这种没有
/// `Z`/偏移量的值当成设备本地时间，从而跳过时区换算，导致 UTC+12 等
/// 时区下显示比真实时间早整整 12 小时（A132）。这里先补上 `Z` 再转
/// 本地时区，保证所有页面按设备时区、24 小时制展示。
DateTime? parseServerTime(Object? raw) {
  final text = '${raw ?? ''}'.trim();
  if (text.isEmpty) return null;
  var normalized = text;
  final hasZone =
      normalized.endsWith('Z') ||
      RegExp(r'[+-]\d{2}:?\d{2}$').hasMatch(normalized);
  if (!hasZone) normalized = '${normalized}Z';
  return DateTime.tryParse(normalized)?.toLocal();
}
