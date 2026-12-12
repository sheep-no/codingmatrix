import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

class LoginDraft {
  const LoginDraft({required this.baseUrl, required this.email});

  final String baseUrl;
  final String email;
}

abstract interface class LoginDraftStore {
  Future<LoginDraft?> read();
  Future<void> save({required String baseUrl, required String email});
}

/// Best-effort persistence for the login screen. No password is stored.
class SharedPreferencesLoginDraftStore implements LoginDraftStore {
  const SharedPreferencesLoginDraftStore();

  static const _key = 'codingmatrix.login.draft.v1';

  @override
  Future<LoginDraft?> read() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final value = prefs.getString(_key);
      if (value == null) return null;
      final decoded = jsonDecode(value);
      if (decoded is! Map) return null;
      final baseUrl = decoded['base_url'];
      final email = decoded['email'];
      if (baseUrl is! String || email is! String) return null;
      return LoginDraft(baseUrl: baseUrl, email: email);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> save({required String baseUrl, required String email}) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _key,
        jsonEncode({'base_url': baseUrl, 'email': email}),
      );
    } catch (_) {
      // Login must remain usable when local preferences are unavailable.
    }
  }
}

final loginDraftStoreProvider = Provider<LoginDraftStore>(
  (ref) => const SharedPreferencesLoginDraftStore(),
);
