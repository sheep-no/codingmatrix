import 'dart:async';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart';

import 'application/app_error_controller.dart';
import 'app.dart';
import 'presentation/app_error_page.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  // The layouts are composed for a portrait phone; clamping the orientation
  // avoids the cramped horizontal variants that overflow the task and chat
  // panels. The manifest pins Android natively; this keeps desktop/web and
  // runtime overrides consistent.
  SystemChrome.setPreferredOrientations(const [
    DeviceOrientation.portraitUp,
    DeviceOrientation.portraitDown,
  ]);
  final container = ProviderContainer();

  void report(Object error, StackTrace stackTrace) {
    scheduleMicrotask(() {
      if (container.read(appErrorProvider) == null) {
        container.read(appErrorProvider.notifier).report(error, stackTrace);
      }
    });
  }

  FlutterError.onError = (details) {
    FlutterError.presentError(details);
    report(details.exception, details.stack ?? StackTrace.current);
  };
  PlatformDispatcher.instance.onError = (error, stackTrace) {
    report(error, stackTrace);
    return true;
  };
  ErrorWidget.builder = (details) {
    report(details.exception, details.stack ?? StackTrace.current);
    return const AppErrorPlaceholder();
  };

  runZonedGuarded(() {
    runApp(
      UncontrolledProviderScope(
        container: container,
        child: const CodingMatrixApp(),
      ),
    );
  }, report);
}
