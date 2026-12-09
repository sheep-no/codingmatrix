import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'application/app_error_controller.dart';
import 'application/auth_controller.dart';
import 'presentation/app_error_page.dart';
import 'presentation/login_page.dart';
import 'presentation/startup_page.dart';
import 'presentation/workbench_page.dart';

/// Linux hosts may have no CJK font installed, which renders Chinese as tofu.
/// Use the bundled Noto Sans CJK SC subset there; other platforms keep their
/// own system fonts.
final String? _uiFontFamily = Platform.isLinux ? 'NotoSansSC' : null;

class CodingMatrixApp extends ConsumerWidget {
  const CodingMatrixApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final error = ref.watch(appErrorProvider);
    if (error != null) {
      return MaterialApp(
        key: const ValueKey('appErrorShell'),
        title: 'CodingMatrix Agent',
        debugShowCheckedModeBanner: false,
        theme: _buildTheme(),
        home: AppErrorPage(
          state: error,
          onRetry: () => ref.read(appErrorProvider.notifier).clear(),
          onExit: () => SystemNavigator.pop(),
        ),
      );
    }

    final auth = ref.watch(authControllerProvider);
    return MaterialApp(
      key: const ValueKey('appShell'),
      title: 'CodingMatrix Agent',
      debugShowCheckedModeBanner: false,
      theme: _buildTheme(),
      home: auth.isRestoring
          ? const StartupPage()
          : auth.isAuthenticated
          ? const WorkbenchPage()
          : const LoginPage(),
    );
  }
}

ThemeData _buildTheme() {
  return ThemeData(
    fontFamily: _uiFontFamily,
    colorScheme: ColorScheme.fromSeed(
      seedColor: const Color(0xFF6D5EF5),
      brightness: Brightness.dark,
    ),
    useMaterial3: true,
    scaffoldBackgroundColor: const Color(0xFF0B0D13),
    // The default Material 3 bar is tall enough that the page title competes
    // with content on phones. Keep a compact bar and a smaller title so the
    // shell stays out of the way.
    appBarTheme: const AppBarTheme(
      toolbarHeight: 52,
      titleTextStyle: TextStyle(
        fontSize: 18,
        fontWeight: FontWeight.w600,
        color: Color(0xFFF2F0FF),
      ),
    ),
    cardTheme: CardThemeData(
      elevation: 0,
      color: const Color(0xFF151923),
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: const BorderSide(color: Color(0xFF252A38)),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: const Color(0xFF10131B),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(color: Color(0xFF2B3140)),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(color: Color(0xFF2B3140)),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(color: Color(0xFF8B80FF), width: 2),
      ),
    ),
    // Material 3 defaults to an inverse (light) snackbar in dark mode, which
    // looked like a pale strip with black text. Keep the app's dark surface and
    // explicit light text so every page gets the same readable contrast.
    snackBarTheme: const SnackBarThemeData(
      backgroundColor: Color(0xFF1F2430),
      contentTextStyle: TextStyle(color: Color(0xFFF2F0FF)),
      actionTextColor: Color(0xFFB9B2FF),
      closeIconColor: Color(0xFFF2F0FF),
      elevation: 6,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(12)),
      ),
    ),
  );
}
