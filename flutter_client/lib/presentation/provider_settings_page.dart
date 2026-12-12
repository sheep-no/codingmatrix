import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../application/auth_controller.dart';
import '../application/provider_key_controller.dart';
import '../infrastructure/errors/failure_text.dart';
import '../infrastructure/provider/provider_key_client.dart';
import 'account_overlays.dart';
import 'shell_scaffold.dart';

String formatProviderExpiry(DateTime? value) {
  if (value == null) return '长期';
  final local = value.toLocal();
  String two(int part) => part.toString().padLeft(2, '0');
  return '${local.year}-${two(local.month)}-${two(local.day)} '
      '${two(local.hour)}:${two(local.minute)}:${two(local.second)}';
}

/// 超过 30 天的授权来自历史长期 Key（当前前端新提交固定 24 小时）。
/// 单独标出，避免与「新提交有效期 24 小时」的说明互相矛盾。
bool providerExpiryIsLongTerm(DateTime? value) {
  if (value == null) return true;
  return value.isAfter(DateTime.now().add(const Duration(days: 30)));
}

class ProviderSettingsPage extends ConsumerStatefulWidget {
  const ProviderSettingsPage({super.key});
  @override
  ConsumerState<ProviderSettingsPage> createState() =>
      _ProviderSettingsPageState();
}

class _ProviderSettingsPageState extends ConsumerState<ProviderSettingsPage> {
  static final _compactOutlineStyle = OutlinedButton.styleFrom(
    visualDensity: VisualDensity.compact,
    padding: const EdgeInsets.symmetric(horizontal: 10),
    minimumSize: const Size(0, 34),
  );

  final keyController = TextEditingController();
  String provider = supportedProviders.first;
  // Bumped on account change so a late submit/test result cannot clear the next
  // account's input or report a success toast for the previous account.
  int _epoch = 0;
  @override
  void initState() {
    super.initState();
    _scheduleLoad();
  }

  void _scheduleLoad() {
    Future.microtask(() {
      if (mounted) ref.read(providerKeyControllerProvider.notifier).load();
    });
  }

  void _resetAccount() {
    _epoch++;
    closeAccountOverlays(context);
    setState(() {
      keyController.clear();
      provider = supportedProviders.first;
    });
    _scheduleLoad();
  }

  void _showResult(String message) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  void dispose() {
    keyController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(
      authControllerProvider.select((s) => s.session?.accessTokenRef),
      (_, __) => _resetAccount(),
    );
    ref.listen(apiBaseUrlProvider, (_, __) => _resetAccount());
    final state = ref.watch(providerKeyControllerProvider);
    final controller = ref.read(providerKeyControllerProvider.notifier);
    return ShellScaffold(
      title: 'Provider 授权',
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          const Text('为内置供应商提交 API Key，授权后可选择用于生成。'),
          const SizedBox(height: 12),
          DropdownButtonFormField<String>(
            initialValue: provider,
            items: supportedProviders
                .map((p) => DropdownMenuItem(value: p, child: Text(p)))
                .toList(),
            onChanged: state.loading
                ? null
                : (v) => setState(() => provider = v!),
            decoration: const InputDecoration(labelText: 'Provider'),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: keyController,
            enabled: !state.loading,
            obscureText: true,
            autocorrect: false,
            enableSuggestions: false,
            decoration: const InputDecoration(
              labelText: 'API Key',
              helperText: '新提交的授权有效期 24 小时；原始 Key 仅用于加密提交',
            ),
          ),
          const SizedBox(height: 12),
          FilledButton(
            onPressed: state.loading
                ? null
                : () async {
                    final epoch = _epoch;
                    final value = keyController.text.trim();
                    if (value.isEmpty) return;
                    final ok = await controller.add(
                      key: value,
                      provider: provider,
                    );
                    if (!mounted || epoch != _epoch) return;
                    if (ok) keyController.clear();
                  },
            child: const Text('添加 Provider Key'),
          ),
          OutlinedButton.icon(
            key: const Key('providerRefreshList'),
            onPressed: state.loading ? null : controller.load,
            icon: const Icon(Icons.refresh),
            label: const Text('刷新列表'),
          ),
          if (state.error != null)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    state.error!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                  if (isStorageFailure(state.error!))
                    const Text('后端存储（Redis）不可用，启用后即可读取和保存 Provider 授权。'),
                ],
              ),
            ),
          if (!state.loading && state.error == null && state.items.isEmpty)
            const Padding(
              padding: EdgeInsets.only(top: 12),
              child: Text('还没有 Provider 授权。选择 Provider、填入 API Key 后点击上方按钮添加。'),
            ),
          const SizedBox(height: 20),
          ...state.items.map(
            (item) => Card(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${item.provider} · 授权 ${state.items.indexOf(item) + 1}',
                    ),
                    Text('${item.status} · ${item.enabled ? '已启用' : '已停用'}'),
                    Text('有效期：${formatProviderExpiry(item.expiresAt)}'),
                    if (providerExpiryIsLongTerm(item.expiresAt))
                      Text(
                        '长期授权（历史数据），建议重新提交以获得 24 小时有效期',
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.error,
                        ),
                      ),
                    Wrap(
                      spacing: 8,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        OutlinedButton.icon(
                          style: _compactOutlineStyle,
                          onPressed: state.loading || !item.isUsable
                              ? null
                              : () => controller.select(item),
                          icon: Icon(
                            state.selected?.token == item.token
                                ? Icons.check_circle
                                : Icons.radio_button_unchecked,
                            size: 18,
                          ),
                          label: Text(
                            state.selected?.token == item.token
                                ? '当前生成授权'
                                : '用于生成',
                          ),
                        ),
                        OutlinedButton.icon(
                          style: _compactOutlineStyle,
                          onPressed: state.loading
                              ? null
                              : () async {
                                  final epoch = _epoch;
                                  final ok = await controller.test(item);
                                  if (!mounted || epoch != _epoch) return;
                                  final error = ref
                                      .read(providerKeyControllerProvider)
                                      .error;
                                  _showResult(
                                    ok ? '连接测试通过' : (error ?? '连接测试失败'),
                                  );
                                },
                          icon: state.testingToken == item.token
                              ? const SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : const Icon(Icons.network_check, size: 18),
                          label: Text(
                            state.testingToken == item.token ? '测试中' : '测试连接',
                          ),
                        ),
                        Switch(
                          value: item.enabled,
                          onChanged: state.loading
                              ? null
                              : (_) async {
                                  final epoch = _epoch;
                                  final targetEnabled = !item.enabled;
                                  final ok = await controller.toggle(item);
                                  if (!mounted || epoch != _epoch) return;
                                  final error = ref
                                      .read(providerKeyControllerProvider)
                                      .error;
                                  _showResult(
                                    ok
                                        ? (targetEnabled
                                              ? '已启用生成授权'
                                              : '已停用生成授权')
                                        : (error ?? '更新 Provider 状态失败'),
                                  );
                                },
                        ),
                        IconButton(
                          tooltip: '删除授权',
                          icon: const Icon(Icons.delete_outline),
                          onPressed: state.loading
                              ? null
                              : () async {
                                  final confirmed = await showDialog<bool>(
                                    context: context,
                                    builder: (dialogContext) => AlertDialog(
                                      title: const Text('删除 Provider Key？'),
                                      content: const Text(
                                        '删除后 Agent 将无法继续使用此授权。',
                                      ),
                                      actions: [
                                        TextButton(
                                          onPressed: () => Navigator.pop(
                                            dialogContext,
                                            false,
                                          ),
                                          child: const Text('取消'),
                                        ),
                                        FilledButton(
                                          onPressed: () => Navigator.pop(
                                            dialogContext,
                                            true,
                                          ),
                                          child: const Text('确认'),
                                        ),
                                      ],
                                    ),
                                  );
                                  if (!mounted) return;
                                  if (confirmed == true) {
                                    await controller.remove(item);
                                  }
                                },
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
