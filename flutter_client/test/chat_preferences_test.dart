import 'package:codingmatrix_desktop/infrastructure/chat/chat_model_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  test('模型选择按账号作用域保存并读回', () async {
    const store = SharedPreferencesChatModelStore();
    await store.save(
      'server|alice',
      const ChatModelPreference(key: 'Qwen/Qwen2.5-7B-Instruct', label: 'Qwen'),
    );

    final alice = await store.read('server|alice');
    expect(alice?.key, 'Qwen/Qwen2.5-7B-Instruct');
    // Another account must not inherit Alice's choice.
    expect(await store.read('server|bob'), isNull);
  });

  test('升级后从旧版全局键迁移模型选择', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'codingmatrix.chat.model.key.v1': 'Qwen/Qwen3-8B',
      'codingmatrix.chat.model.label.v1': 'Qwen3 8B',
    });
    const store = SharedPreferencesChatModelStore();

    final migrated = await store.read('server|alice');
    expect(migrated?.key, 'Qwen/Qwen3-8B');
    expect(migrated?.label, 'Qwen3 8B');

    // The migration is written to the scoped key so a later read is local.
    final prefs = await SharedPreferences.getInstance();
    expect(
      prefs.getString('codingmatrix.chat.model.v2:server|alice.key'),
      'Qwen/Qwen3-8B',
    );
  });

  test('选择自动选择会清掉该账号已保存的模型', () async {
    const store = SharedPreferencesChatModelStore();
    await store.save(
      'server|alice',
      const ChatModelPreference(key: 'Qwen/Qwen3-8B', label: 'Qwen3 8B'),
    );
    await store.save(
      'server|alice',
      const ChatModelPreference(key: '', label: '自动选择'),
    );

    expect(await store.read('server|alice'), isNull);
  });

  test('联网搜索开关按账号保存并读回', () async {
    const store = SharedPreferencesChatSearchStore();
    expect(await store.read('server|alice'), isNull);

    await store.save('server|alice', true);
    expect(await store.read('server|alice'), isTrue);
    // Another account starts unset rather than inheriting Alice's switch.
    expect(await store.read('server|bob'), isNull);
  });
}
