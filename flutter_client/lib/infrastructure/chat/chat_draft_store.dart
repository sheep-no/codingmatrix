import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Keeps the unsent composer text for the current process.
///
/// A token expiry tears down `ChatPage` and shows the login page; without a
/// store outside the widget the user would lose whatever they had typed even
/// after signing back into the same account. Drafts are keyed by username so
/// one account can never inherit another account's text, and they are dropped
/// on an explicit account switch.
class ChatDraftStore {
  final Map<String, String> _drafts = {};

  String? read(String username) => _drafts[username];

  void save(String username, String text) {
    if (text.trim().isEmpty) {
      _drafts.remove(username);
      return;
    }
    _drafts[username] = text;
  }

  void clear(String username) => _drafts.remove(username);

  void clearAll() => _drafts.clear();
}

final chatDraftStoreProvider = Provider<ChatDraftStore>(
  (ref) => ChatDraftStore(),
);
