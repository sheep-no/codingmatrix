import 'dart:io';

import 'package:flutter/services.dart';

/// Opens an http(s) link in the platform browser.
///
/// Returns true when the platform accepted the request. When no handler is
/// available (desktop/test environments, or a misconfigured device) the link is
/// copied to the clipboard so the user can still reach it, and false is
/// returned so the caller can surface a hint.
Future<bool> openExternalUrl(String url) async {
  final uri = Uri.tryParse(url);
  if (uri == null || !(uri.isScheme('http') || uri.isScheme('https'))) {
    return false;
  }
  try {
    if (Platform.isAndroid || Platform.isIOS) {
      await const MethodChannel(
        'codingmatrix/links',
      ).invokeMethod<void>('open', {'url': uri.toString()});
      return true;
    }
    final opener = Platform.isMacOS
        ? 'open'
        : Platform.isWindows
        ? 'rundll32'
        : 'xdg-open';
    final args = Platform.isWindows
        ? ['url.dll,FileProtocolHandler', uri.toString()]
        : [uri.toString()];
    final result = await Process.run(opener, args);
    if (result.exitCode == 0) return true;
  } catch (_) {
    // Fall through to the clipboard fallback below.
  }
  await Clipboard.setData(ClipboardData(text: uri.toString()));
  return false;
}
