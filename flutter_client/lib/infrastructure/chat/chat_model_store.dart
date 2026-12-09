import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The model the user picked for the chat composer.
///
/// An empty [key] means the server picks a model automatically, which is the
/// default until the user chooses one.
class ChatModelPreference {
  const ChatModelPreference({required this.key, required this.label});

  final String key;
  final String label;
}

abstract interface class ChatModelStore {
  Future<ChatModelPreference?> read(String scope);
  Future<void> save(String scope, ChatModelPreference preference);
}

class SharedPreferencesChatModelStore implements ChatModelStore {
  const SharedPreferencesChatModelStore();

  static const _prefix = 'codingmatrix.chat.model.v2:';
  // Read the pre-account-scoped keys once so an upgrade keeps the last picked
  // model instead of silently falling back to auto.
  static const _legacyKeyField = 'codingmatrix.chat.model.key.v1';
  static const _legacyLabelField = 'codingmatrix.chat.model.label.v1';

  @override
  Future<ChatModelPreference?> read(String scope) async {
    final prefs = await SharedPreferences.getInstance();
    final key = prefs.getString('$_prefix$scope.key');
    final label = prefs.getString('$_prefix$scope.label');
    if (key == null || key.isEmpty) {
      final legacyKey = prefs.getString(_legacyKeyField);
      final legacyLabel = prefs.getString(_legacyLabelField);
      if (legacyKey == null ||
          legacyKey.isEmpty ||
          legacyLabel == null ||
          legacyLabel.isEmpty) {
        return null;
      }
      final migrated = ChatModelPreference(key: legacyKey, label: legacyLabel);
      await save(scope, migrated);
      return migrated;
    }
    if (label == null || label.isEmpty) return null;
    return ChatModelPreference(key: key, label: label);
  }

  @override
  Future<void> save(String scope, ChatModelPreference preference) async {
    final prefs = await SharedPreferences.getInstance();
    final keyField = '$_prefix$scope.key';
    final labelField = '$_prefix$scope.label';
    if (preference.key.isEmpty) {
      await prefs.remove(keyField);
      await prefs.remove(labelField);
      return;
    }
    await prefs.setString(keyField, preference.key);
    await prefs.setString(labelField, preference.label);
  }
}

/// Persists the "联网搜索" switch per account so it survives a process restart
/// the same way the model choice does.
abstract interface class ChatSearchStore {
  Future<bool?> read(String scope);
  Future<void> save(String scope, bool enabled);
}

class SharedPreferencesChatSearchStore implements ChatSearchStore {
  const SharedPreferencesChatSearchStore();

  static const _prefix = 'codingmatrix.chat.search.v1:';

  @override
  Future<bool?> read(String scope) async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool('$_prefix$scope');
  }

  @override
  Future<void> save(String scope, bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('$_prefix$scope', enabled);
  }
}

final chatSearchStoreProvider = Provider<ChatSearchStore>(
  (ref) => const SharedPreferencesChatSearchStore(),
);

final chatModelStoreProvider = Provider<ChatModelStore>(
  (ref) => const SharedPreferencesChatModelStore(),
);
