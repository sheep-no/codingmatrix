import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Outcome of a direct save into the public Downloads folder.
///
/// [path] is the location the platform actually used, which may differ from
/// the requested name when the file is renamed to avoid clobbering a file owned
/// by another app. [overwritten] is true when an existing file owned by this
/// app was replaced in place.
class DownloadsSaveResult {
  const DownloadsSaveResult({
    required this.path,
    required this.fileName,
    this.overwritten = false,
  });

  final String path;
  final String fileName;
  final bool overwritten;
}

/// Writes a downloaded artifact into the platform's public Downloads folder.
///
/// Android 10+ can do this without a storage permission through MediaStore, so
/// the file is immediately visible in the system file manager. Older Android
/// versions report [isSupported] as false and callers fall back to the SAF
/// picker.
class DownloadsSaver {
  DownloadsSaver({MethodChannel? channel, bool Function()? isSupported})
    : _channel = channel ?? const MethodChannel('codingmatrix/downloads'),
      _isSupported = isSupported ?? _defaultIsSupported;

  final MethodChannel _channel;
  final bool Function() _isSupported;

  static bool _defaultIsSupported() => Platform.isAndroid;

  bool get isSupported => _isSupported();

  /// Returns the saved location, or null when the platform cannot save directly.
  Future<DownloadsSaveResult?> save(
    String sourcePath, {
    required String fileName,
    required String mimeType,
  }) async {
    if (!isSupported) return null;
    try {
      final raw = await _channel.invokeMethod<Object?>('save', {
        'sourcePath': sourcePath,
        'fileName': fileName,
        'mimeType': mimeType,
      });
      return _parseResult(raw);
    } on MissingPluginException {
      return null;
    } on PlatformException catch (error) {
      if (error.code == 'unsupported') return null;
      rethrow;
    }
  }

  static DownloadsSaveResult? _parseResult(Object? raw) {
    String? path;
    var overwritten = false;
    if (raw is Map) {
      path = raw['path'] as String?;
      overwritten = raw['overwritten'] == true;
    } else if (raw is String) {
      // Keeps older platform implementations and test doubles working.
      path = raw;
    }
    if (path == null || path.isEmpty) return null;
    final fileName = path.split(RegExp(r'[\\/]')).last;
    return DownloadsSaveResult(
      path: path,
      fileName: fileName,
      overwritten: overwritten,
    );
  }
}

final downloadsSaverProvider = Provider<DownloadsSaver>(
  (ref) => DownloadsSaver(),
);
