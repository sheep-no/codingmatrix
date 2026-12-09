import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../application/auth_controller.dart';
import '../application/model_service_controller.dart';
import '../infrastructure/provider/dynamic_provider_client.dart';
import 'account_overlays.dart';
import 'shell_scaffold.dart';

class DynamicProviderPage extends ConsumerStatefulWidget {
  const DynamicProviderPage({super.key});
  @override
  ConsumerState<DynamicProviderPage> createState() =>
      _DynamicProviderPageState();
}

class _DynamicProviderPageState extends ConsumerState<DynamicProviderPage> {
  final _formKey = GlobalKey<FormState>();
  final name = TextEditingController(),
      url = TextEditingController(),
      key = TextEditingController();
  String protocol = 'openai';
  bool loading = false;
  String? error;
  List<DynamicProvider> items = const [];
  // Bumped on account change so a late response cannot write the previous
  // account's providers or error into the new account's page state.
  int _epoch = 0;
  DynamicProviderClient get client =>
      DynamicProviderClient(ref.read(authenticatedClientProvider));
  @override
  void initState() {
    super.initState();
    name.addListener(_onDraftChanged);
    url.addListener(_onDraftChanged);
    key.addListener(_onDraftChanged);
    Future.microtask(load);
  }

  @override
  void dispose() {
    name.removeListener(_onDraftChanged);
    url.removeListener(_onDraftChanged);
    key.removeListener(_onDraftChanged);
    name.dispose();
    url.dispose();
    key.dispose();
    super.dispose();
  }

  // 表单内容变化时刷新「添加供应商」的空态样式。
  void _onDraftChanged() {
    if (mounted) setState(() {});
  }

  bool get _draftIncomplete =>
      name.text.trim().isEmpty ||
      url.text.trim().isEmpty ||
      key.text.trim().isEmpty;

  void _resetAccount() {
    _epoch++;
    closeAccountOverlays(context);
    name.clear();
    url.clear();
    key.clear();
    setState(() {
      protocol = 'openai';
      items = const [];
      error = null;
      loading = false;
    });
    load();
  }

  Future<void> load() async {
    final epoch = _epoch;
    try {
      final result = await client.list();
      if (!mounted || epoch != _epoch) return;
      setState(() => items = result);
    } catch (e) {
      if (!mounted || epoch != _epoch) return;
      setState(() => error = '$e');
    }
  }

  Future<void> run(Future<void> Function() action) async {
    if (loading || !mounted) return;
    final epoch = _epoch;
    setState(() {
      loading = true;
      error = null;
    });
    try {
      await action();
      if (epoch != _epoch) return;
      await load();
    } catch (e) {
      if (mounted && epoch == _epoch) setState(() => error = '$e');
    } finally {
      if (mounted && epoch == _epoch) setState(() => loading = false);
    }
  }

  /// 底部状态卡：只有服务端能判断默认通道是否可用，因此按探测结果分三态
  /// 展示，避免在默认通道可用时误报「未配置模型服务」。
  Widget _statusCard(AsyncValue<ModelServiceStatus> status) {
    final theme = Theme.of(context);
    String message;
    if (status.isLoading) {
      return const SizedBox.shrink();
    }
    final value = status.valueOrNull;
    if (value == null) {
      message = '无法确认模型服务状态，请稍后重试。';
    } else if (value.storageUnavailable) {
      message = 'Key 存储服务暂不可用，请稍后重试；已保存的 Key 不会丢失。';
    } else if (value.configured) {
      final defaultName = value.defaultChannelName.isEmpty
          ? '默认通道'
          : value.defaultChannelName;
      message = '当前使用默认通道（$defaultName）。添加自定义供应商或提交 Provider API Key 后可改用自有通道。';
    } else if (value.invalidKeys > 0) {
      message = '已提交的 Key 校验失败，请重新授权或使用默认通道。';
    } else {
      message =
          '未配置模型服务。添加一个自定义供应商，或到「Provider 授权」提交 API Key 后，'
          '聊天、Agent 工作台与 GirlAI 才能生成回复。';
    }
    return Card(
      color: theme.colorScheme.surfaceContainerHighest,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Text(message),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(
      authControllerProvider.select((s) => s.session?.accessTokenRef),
      (_, __) => _resetAccount(),
    );
    ref.listen(apiBaseUrlProvider, (_, __) => _resetAccount());
    final serviceStatus = ref.watch(modelServiceStatusProvider);
    // 页面仅在登录后可达；权限未知时保持可编辑并交由后端鉴权，只有明确为
    // normal 的账号才前置进入只读态，避免用户填完表单才收到 403。
    final permissionLevel = ref.watch(
      authControllerProvider.select((s) => s.session?.permissionLevel),
    );
    final isAdmin = switch (permissionLevel) {
      'admin' || 'superadmin' => true,
      'normal' => false,
      _ => true,
    };
    return ShellScaffold(
      title: '自定义 Provider',
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          const Text('添加自定义 Base URL 的模型供应商；内置供应商请使用「Provider 授权」。'),
          if (!isAdmin) ...[
            const SizedBox(height: 12),
            Card(
              color: Theme.of(context).colorScheme.errorContainer,
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Text(
                  '当前账号无管理员权限，无法添加或修改自定义供应商。'
                  '你可以查看列表；如需调整请联系管理员。',
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.onErrorContainer,
                  ),
                ),
              ),
            ),
          ],
          const SizedBox(height: 12),
          Form(
            key: _formKey,
            autovalidateMode: AutovalidateMode.onUserInteraction,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextFormField(
                  controller: name,
                  enabled: isAdmin,
                  decoration: const InputDecoration(labelText: '名称'),
                  validator: (value) => value == null || value.trim().isEmpty
                      ? '请输入供应商名称'
                      : null,
                ),
                const SizedBox(height: 12),
                TextFormField(
                  controller: url,
                  enabled: isAdmin,
                  decoration: const InputDecoration(labelText: 'Base URL'),
                  validator: (value) => value == null || value.trim().isEmpty
                      ? '请输入 Base URL'
                      : null,
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<String>(
                  // Keyed by the current protocol so resetting the draft on
                  // account change actually moves the selection back to the
                  // default.
                  key: ValueKey(protocol),
                  initialValue: protocol,
                  items: const [
                    DropdownMenuItem(
                      value: 'openai',
                      child: Text('OpenAI 协议'),
                    ),
                    DropdownMenuItem(
                      value: 'anthropic',
                      child: Text('Anthropic 协议'),
                    ),
                  ],
                  onChanged: loading || !isAdmin
                      ? null
                      : (v) => setState(() => protocol = v!),
                  decoration: const InputDecoration(labelText: '协议'),
                ),
                const SizedBox(height: 12),
                TextFormField(
                  controller: key,
                  enabled: isAdmin,
                  obscureText: true,
                  decoration: const InputDecoration(labelText: 'API Key'),
                  validator: (value) => value == null || value.trim().isEmpty
                      ? '请输入 API Key'
                      : null,
                ),
                const SizedBox(height: 8),
                Opacity(
                  opacity: _draftIncomplete || !isAdmin ? 0.5 : 1,
                  child: FilledButton(
                    onPressed: loading || !isAdmin
                        ? null
                        : () {
                            // 先做前端必填校验，缺字段时不打接口，直接给出
                            // 行内提示，避免空表单落到底部红字。
                            if (!(_formKey.currentState?.validate() ?? false)) {
                              return;
                            }
                            run(() async {
                              final epoch = _epoch;
                              await client.add(
                                name: name.text.trim(),
                                baseUrl: url.text.trim(),
                                protocol: protocol,
                                apiKey: key.text.trim(),
                              );
                              if (!mounted || epoch != _epoch) return;
                              name.clear();
                              url.clear();
                              key.clear();
                            });
                          },
                    child: const Text('添加供应商'),
                  ),
                ),
              ],
            ),
          ),
          if (error != null)
            Text(
              error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          const Divider(),
          if (!loading && items.isEmpty && error == null)
            _statusCard(serviceStatus),
          for (final item in items)
            Card(
              child: ListTile(
                title: Text(item.name),
                subtitle: Text(
                  '${item.baseUrl}\n${item.protocol} · ${item.models.length} 个模型${item.syncError.isEmpty ? '' : '\n同步失败: ${item.syncError}'}',
                ),
                isThreeLine: true,
                trailing: PopupMenuButton<String>(
                  enabled: !loading && isAdmin,
                  onSelected: (action) => run(() async {
                    if (action == 'toggle') await client.toggle(item.id);
                    if (action == 'sync') await client.sync(item.id);
                    if (action == 'test') await client.test(item.id);
                    if (action == 'delete') await client.delete(item.id);
                  }),
                  itemBuilder: (_) => [
                    PopupMenuItem(
                      value: 'toggle',
                      child: Text(item.enabled ? '停用' : '启用'),
                    ),
                    const PopupMenuItem(value: 'sync', child: Text('同步模型')),
                    const PopupMenuItem(value: 'test', child: Text('测试连接')),
                    const PopupMenuItem(value: 'delete', child: Text('删除')),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}
