import 'package:flutter/material.dart';

/// First frame while the saved session is being restored.
///
/// The restore path can take several seconds on a cold start. Show the product
/// identity and a layout skeleton instead of a bare progress indicator so the
/// window never looks like a failed black screen.
class StartupPage extends StatelessWidget {
  const StartupPage({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurfaceVariant;
    return Scaffold(
      key: const Key('startupPage'),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 460),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 76,
                    height: 76,
                    decoration: BoxDecoration(
                      color: theme.colorScheme.primaryContainer,
                      borderRadius: BorderRadius.circular(22),
                    ),
                    child: Icon(
                      Icons.auto_awesome,
                      size: 36,
                      color: theme.colorScheme.onPrimaryContainer,
                    ),
                  ),
                  const SizedBox(height: 20),
                  Text(
                    'CodingMatrix Agent',
                    key: const Key('startupBrand'),
                    style: theme.textTheme.headlineSmall,
                  ),
                  const SizedBox(height: 8),
                  Text('正在恢复登录状态…', style: TextStyle(color: muted)),
                  const SizedBox(height: 20),
                  const SizedBox(
                    width: 180,
                    child: LinearProgressIndicator(
                      key: Key('startupProgress'),
                      minHeight: 4,
                    ),
                  ),
                  const SizedBox(height: 36),
                  ExcludeSemantics(
                    child: Column(
                      children: const [
                        _StartupSkeleton(lines: 2, height: 132),
                        SizedBox(height: 14),
                        _StartupSkeleton(lines: 3, height: 168),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _StartupSkeleton extends StatelessWidget {
  const _StartupSkeleton({required this.lines, required this.height});

  final int lines;
  final double height;

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.surfaceContainerHighest;
    return Container(
      height: height,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: const Color(0xFF151923),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0xFF252A38)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 120,
            height: 12,
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(6),
            ),
          ),
          const SizedBox(height: 16),
          for (var index = 0; index < lines; index++) ...[
            Container(
              width: index.isEven ? double.infinity : 220,
              height: 10,
              decoration: BoxDecoration(
                color: color.withValues(alpha: 0.7),
                borderRadius: BorderRadius.circular(5),
              ),
            ),
            if (index != lines - 1) const SizedBox(height: 12),
          ],
        ],
      ),
    );
  }
}
