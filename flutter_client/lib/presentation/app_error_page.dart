import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../application/app_error_controller.dart';

class AppErrorPage extends StatelessWidget {
  const AppErrorPage({
    super.key,
    required this.state,
    required this.onRetry,
    this.onExit,
  });

  final AppErrorState state;
  final VoidCallback onRetry;
  final VoidCallback? onExit;

  String get _summary {
    final text = state.error.toString().trim();
    if (text.isEmpty) return state.error.runtimeType.toString();
    return text.length <= 240 ? text : '${text.substring(0, 240)}…';
  }

  Future<void> _copyDetails(BuildContext context) async {
    await Clipboard.setData(
      ClipboardData(
        text:
            'CodingMatrix Agent 界面异常\n'
            '类型：${state.error.runtimeType}\n'
            '时间：${state.reportedAt.toIso8601String()}\n'
            '错误：${state.error}\n\n'
            '${state.stackTrace}',
      ),
    );
    if (!context.mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('错误信息已复制')));
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Scaffold(
      key: const Key('appErrorPage'),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 520),
              child: Card(
                child: Padding(
                  padding: const EdgeInsets.all(28),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Icon(
                        Icons.warning_amber_rounded,
                        size: 48,
                        color: colors.error,
                      ),
                      const SizedBox(height: 16),
                      Text(
                        '应用界面遇到问题',
                        textAlign: TextAlign.center,
                        style: Theme.of(context).textTheme.headlineSmall,
                      ),
                      const SizedBox(height: 8),
                      Text(
                        '已捕获异常，可以重新加载。若反复出现，请复制错误信息反馈。',
                        textAlign: TextAlign.center,
                        style: Theme.of(context).textTheme.bodyMedium,
                      ),
                      const SizedBox(height: 20),
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: colors.errorContainer,
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: SelectableText(
                          _summary,
                          key: const Key('appErrorSummary'),
                          style: TextStyle(
                            color: colors.onErrorContainer,
                            fontSize: 13,
                          ),
                        ),
                      ),
                      const SizedBox(height: 20),
                      FilledButton(
                        key: const Key('appErrorRetry'),
                        onPressed: onRetry,
                        child: const Text('重新加载'),
                      ),
                      const SizedBox(height: 8),
                      TextButton.icon(
                        key: const Key('appErrorCopy'),
                        onPressed: () => _copyDetails(context),
                        icon: const Icon(Icons.copy_all_outlined),
                        label: const Text('复制错误信息'),
                      ),
                      if (onExit != null)
                        TextButton(
                          key: const Key('appErrorExit'),
                          onPressed: onExit,
                          child: const Text('退出应用'),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Used by [ErrorWidget.builder]. It only depends on Flutter widgets because it
/// can run while the surrounding application is already failing to build.
class AppErrorPlaceholder extends StatelessWidget {
  const AppErrorPlaceholder({super.key});

  @override
  Widget build(BuildContext context) {
    return const Directionality(
      textDirection: TextDirection.ltr,
      child: ColoredBox(
        color: Color(0xFF0B0D13),
        child: Center(
          child: Padding(
            padding: EdgeInsets.all(24),
            child: Text(
              '界面加载失败，请重新打开应用',
              textAlign: TextAlign.center,
              style: TextStyle(color: Color(0xFFE7E9F0), fontSize: 16),
            ),
          ),
        ),
      ),
    );
  }
}
