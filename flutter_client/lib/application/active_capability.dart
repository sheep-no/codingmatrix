import 'package:flutter_riverpod/flutter_riverpod.dart';

/// 工作台当前激活的能力 id。
///
/// 常驻 `IndexedStack` 的页面不会在切回时重建，只能靠这个信号判断自己
/// 重新可见并刷新数据，避免用户必须重启应用才能看到新内容。
final activeCapabilityProvider = StateProvider<String>((ref) => 'agent');
