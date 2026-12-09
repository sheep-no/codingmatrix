import 'package:flutter_riverpod/flutter_riverpod.dart';

class AppErrorState {
  const AppErrorState({
    required this.error,
    required this.stackTrace,
    required this.reportedAt,
  });

  final Object error;
  final StackTrace stackTrace;
  final DateTime reportedAt;
}

/// Holds the first uncaught application error so the root can replace the
/// broken widget tree with a recoverable fallback page.
class AppErrorController extends StateNotifier<AppErrorState?> {
  AppErrorController([super.initial]);

  void report(Object error, StackTrace stackTrace) {
    if (!mounted || state != null) return;
    state = AppErrorState(
      error: error,
      stackTrace: stackTrace,
      reportedAt: DateTime.now(),
    );
  }

  void clear() {
    if (mounted) state = null;
  }
}

final appErrorProvider =
    StateNotifierProvider<AppErrorController, AppErrorState?>(
      (ref) => AppErrorController(),
    );
