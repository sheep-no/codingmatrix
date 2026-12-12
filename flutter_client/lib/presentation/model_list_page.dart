import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../application/auth_controller.dart';
import '../domain/models/model_info.dart';
import '../infrastructure/model/model_client.dart';
import 'account_overlays.dart';
import 'shell_scaffold.dart';

class ModelListPage extends ConsumerStatefulWidget {
  const ModelListPage({super.key});
  @override
  ConsumerState<ModelListPage> createState() => _ModelListPageState();
}

class _ModelListPageState extends ConsumerState<ModelListPage> {
  List<ModelInfo> models = const [];
  String? error;
  bool loading = true;
  bool _fetching = false;
  bool _switching = false;
  // Bumped on account change so the previous account's in-flight load neither
  // blocks the new one nor writes its models into the new account's state.
  int _epoch = 0;
  @override
  void initState() {
    super.initState();
    Future.microtask(load);
  }

  void _resetAccount() {
    _epoch++;
    _fetching = false;
    _switching = false;
    closeAccountOverlays(context);
    setState(() {
      models = const [];
      error = null;
      loading = true;
    });
    load();
  }

  String? get _defaultModelId {
    for (final model in models) {
      if (model.isDefault) return model.id;
    }
    return null;
  }

  Future<void> _showSwitchPermissionHint() {
    return showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const Key('modelSwitchPermissionDialog'),
        title: const Text('无法切换默认模型'),
        content: const Text('默认模型由超级管理员统一配置，当前账号只有查看权限。'),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('知道了'),
          ),
        ],
      ),
    );
  }

  Future<void> load({bool showSpinner = true}) async {
    if (_fetching) return;
    final epoch = _epoch;
    _fetching = true;
    if (showSpinner) setState(() => loading = true);
    try {
      final result = await ModelClient(ref.read(authenticatedClientProvider))
          .list();
      if (!mounted || epoch != _epoch) return;
      setState(() {
        models = result;
        error = null;
        loading = false;
      });
    } catch (e) {
      if (!mounted || epoch != _epoch) return;
      setState(() {
        error = '$e';
        loading = false;
      });
    } finally {
      if (epoch == _epoch) _fetching = false;
    }
  }

  Future<void> _switchDefault() async {
    final current = _defaultModelId;
    var selected = current;
    final target = await showDialog<String>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          key: const Key('modelSwitchDialog'),
          title: const Text('切换默认模型'),
          content: SizedBox(
            width: double.maxFinite,
            child: ListView(
              shrinkWrap: true,
              children: [
                for (final model in models)
                  ListTile(
                    key: Key('modelDefaultOption_${model.id}'),
                    selected: selected == model.id,
                    leading: Icon(
                      selected == model.id
                          ? Icons.check_circle
                          : Icons.radio_button_unchecked,
                    ),
                    title: Text(model.name),
                    subtitle: model.id == current ? const Text('当前默认') : null,
                    onTap: () => setDialogState(() => selected = model.id),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('取消'),
            ),
            FilledButton(
              key: const Key('modelDefaultConfirm'),
              onPressed: selected == null
                  ? null
                  : () => Navigator.pop(dialogContext, selected),
              child: const Text('确认切换'),
            ),
          ],
        ),
      ),
    );
    if (target == null || target == current || !mounted) return;

    final epoch = _epoch;
    setState(() => _switching = true);
    try {
      await ModelClient(ref.read(authenticatedClientProvider))
          .switchDefault(target);
      if (!mounted || epoch != _epoch) return;
      await load(showSpinner: false);
      if (!mounted || epoch != _epoch) return;
      final name = models
          .firstWhere(
            (model) => model.id == target,
            orElse: () => ModelInfo(
              id: target,
              name: target,
              modelKey: '',
              description: '',
            ),
          )
          .name;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text('默认模型已切换为 $name')));
    } catch (e) {
      if (mounted && epoch == _epoch) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(content: Text('切换失败：$e')));
      }
    } finally {
      if (mounted && epoch == _epoch) setState(() => _switching = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(
      authControllerProvider.select((s) => s.session?.accessTokenRef),
      (_, __) => _resetAccount(),
    );
    ref.listen(apiBaseUrlProvider, (_, __) => _resetAccount());
    final canSwitch =
        ref.watch(
          authControllerProvider.select(
            (state) => state.session?.permissionLevel,
          ),
        ) ==
        'superadmin';
    return ShellScaffold(
      title: '模型列表',
      actions: [
        IconButton(
          key: const Key('modelSwitchDefaultAction'),
          tooltip: canSwitch ? '切换默认模型' : '查看切换权限',
          onPressed: loading || _switching || models.isEmpty
              ? null
              : canSwitch
              ? _switchDefault
              : _showSwitchPermissionHint,
          icon: Icon(canSwitch ? Icons.swap_horiz : Icons.lock_outline),
        ),
        IconButton(
          onPressed: loading || _switching ? null : load,
          icon: const Icon(Icons.refresh),
        ),
      ],
      body: loading
          ? const Center(child: CircularProgressIndicator())
          : error != null
          ? Center(child: Text(error!))
          : ListView(
              padding: const EdgeInsets.all(12),
              children: [
                Card(
                  key: const Key('modelListReadOnlyHint'),
                  color: Theme.of(context).colorScheme.surfaceContainerHighest,
                  child: ListTile(
                    leading: Icon(
                      canSwitch ? Icons.info_outline : Icons.lock_outline,
                    ),
                    title: const Text('模型配置只读'),
                    subtitle: Text(
                      canSwitch
                          ? '默认模型由超级管理员统一配置，可通过右上角切换。'
                          : '默认模型由超级管理员统一配置，当前账号仅可查看。',
                    ),
                  ),
                ),
                for (final model in models)
                  Card(
                    child: ListTile(
                      title: Text(model.name),
                      subtitle: Text(
                        '${model.description}\n${model.capabilities.join(' · ')}',
                      ),
                      isThreeLine: true,
                      trailing: model.isDefault
                          ? const Chip(label: Text('默认'))
                          : null,
                    ),
                  ),
              ],
            ),
    );
  }
}
