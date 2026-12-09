import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../application/auth_controller.dart';
import '../application/active_capability.dart';
import '../application/background_tasks.dart';
import '../application/capability_registry.dart';
import '../application/workbench_controller.dart';
import '../domain/models/capability.dart';
import 'account_overlays.dart';
import 'capability_nav.dart';
import 'shell_scaffold.dart';

/// Application shell: renders the grouped capability navigation and keeps the
/// opened capability pages alive in an [IndexedStack].
class WorkbenchPage extends ConsumerStatefulWidget {
  const WorkbenchPage({super.key, this.onExit});

  /// Tests inject this to observe the root back action without closing the
  /// host process.
  final VoidCallback? onExit;

  @override
  ConsumerState<WorkbenchPage> createState() => _WorkbenchPageState();
}

class _WorkbenchPageState extends ConsumerState<WorkbenchPage> {
  static const _wideBreakpoint = 900.0;

  final _scaffoldKey = GlobalKey<ScaffoldState>();
  final Map<String, Widget> _panes = <String, Widget>{};
  final List<String> _openIds = <String>[];
  final List<String> _history = <String>[];
  String _activeId = 'agent';
  bool _drawerOpen = false;

  void _resetAccount() {
    closeAccountOverlays(context);
    _panes.clear();
    _openIds.clear();
    _history.clear();
    _activeId = 'agent';
    _drawerOpen = false;
    _publishActive();
  }

  void _publishActive() {
    if (!mounted) return;
    ref.read(activeCapabilityProvider.notifier).state = _activeId;
  }

  void _select(Capability capability, {required bool wide}) {
    if (!wide) {
      _scaffoldKey.currentState?.closeDrawer();
    }
    setState(() {
      if (capability.id == 'agent') {
        _history.clear();
      } else if (capability.id != _activeId) {
        _history.remove(capability.id);
        _history.add(_activeId);
      }
      if (!_panes.containsKey(capability.id)) {
        _panes[capability.id] = capability.builder();
        _openIds.add(capability.id);
      }
      _activeId = capability.id;
    });
    _publishActive();
  }

  void _jumpTo(String id) {
    final visible = visibleCapabilities(
      ref.read(authControllerProvider).session?.permissionLevel,
    );
    for (final capability in visible) {
      if (capability.id != id) continue;
      _select(
        capability,
        wide: MediaQuery.sizeOf(context).width >= _wideBreakpoint,
      );
      return;
    }
  }

  void _goBack() {
    if (_history.isNotEmpty) {
      final target = _history.removeLast();
      setState(() => _activeId = target);
      _publishActive();
      return;
    }
    if (_activeId != 'agent') {
      setState(() => _activeId = 'agent');
      _publishActive();
    }
  }

  /// Leaving the PPT page while a deck is still rendering used to drop the
  /// user straight into Agent home with no signal that work continues. Ask
  /// first and name where the background result will appear.
  Future<void> _goBackFromPptIfBusy() async {
    if (_activeId != 'ppt' || !ref.read(pptGenerationBusyProvider)) {
      _goBack();
      return;
    }
    final leave = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const Key('pptBusyBackDialog'),
        title: const Text('PPT 仍在生成'),
        content: const Text('生成会在后台继续。可停留在本页等待完成，或返回工作台后从「任务队列」查看进度。'),
        actions: [
          TextButton(
            key: const Key('pptBusyStayButton'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('留在本页'),
          ),
          FilledButton(
            key: const Key('pptBusyLeaveButton'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('返回工作台'),
          ),
        ],
      ),
    );
    if (leave == true && mounted) _goBack();
  }

  void _exitApp() {
    final onExit = widget.onExit;
    if (onExit != null) {
      onExit();
      return;
    }
    SystemNavigator.pop();
  }

  Future<void> _confirmLogout() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const Key('logoutConfirmDialog'),
        title: const Text('退出登录？'),
        content: const Text('退出后需要重新输入邮箱和密码登录。当前生成任务不会被停止，本地连接会断开。'),
        actions: [
          TextButton(
            key: const Key('logoutCancelButton'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('logoutConfirmButton'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('退出登录'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await ref.read(workbenchControllerProvider.notifier).disconnect();
    if (mounted) {
      await ref.read(authControllerProvider.notifier).logout();
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(
      authControllerProvider.select((s) => s.session?.accessTokenRef),
      (_, __) => _resetAccount(),
    );
    ref.listen(apiBaseUrlProvider, (_, __) => _resetAccount());
    final auth = ref.watch(authControllerProvider);
    final pptBusy = ref.watch(pptGenerationBusyProvider);
    final session = auth.session;
    final visible = visibleCapabilities(session?.permissionLevel);

    // Drop panes the current session may no longer see, then fall back to the
    // always-visible Agent home when the active capability is gone.
    final visibleIds = visible.map((capability) => capability.id).toSet();
    _openIds.removeWhere((id) {
      if (visibleIds.contains(id)) return false;
      _panes.remove(id);
      return true;
    });
    _history.removeWhere((id) => !visibleIds.contains(id));
    if (!visibleIds.contains(_activeId)) {
      _activeId = 'agent';
    }
    final active = visible.firstWhere(
      (capability) => capability.id == _activeId,
      orElse: () => visible.first,
    );
    _activeId = active.id;
    // build 期间不能直接改 provider，放到帧后同步，覆盖账号切换等隐式跳转。
    WidgetsBinding.instance.addPostFrameCallback((_) => _publishActive());
    if (!_panes.containsKey(active.id)) {
      _panes[active.id] = active.builder();
      _openIds.add(active.id);
    }

    final wide = MediaQuery.sizeOf(context).width >= _wideBreakpoint;
    final nav = CapabilityNav(
      capabilities: visible,
      activeId: _activeId,
      onSelected: (capability) => _select(capability, wide: wide),
    );
    final content = ShellScope(
      child: IndexedStack(
        index: _openIds.indexOf(_activeId),
        children: [for (final id in _openIds) _panes[id]!],
      ),
    );

    return PopScope<void>(
      // Never let Android pop the root route: doing so leaves an empty
      // Navigator and a blank white window. The shell handles drawer/history
      // navigation itself and exits the activity only at the root.
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_drawerOpen) {
          _scaffoldKey.currentState?.closeDrawer();
          return;
        }
        if (_activeId != 'agent' || _history.isNotEmpty) {
          _goBackFromPptIfBusy();
          return;
        }
        _exitApp();
      },
      child: Scaffold(
        key: _scaffoldKey,
        onDrawerChanged: (open) {
          // The drawer covers the lower half of the screen; leaving the IME up
          // hides the task queue / file center entries behind the keyboard.
          if (open) {
            FocusManager.instance.primaryFocus?.unfocus();
            SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
          }
          if (_drawerOpen != open) setState(() => _drawerOpen = open);
        },
        appBar: AppBar(
          title: Text(active.label),
          actions: [
            if (session != null && MediaQuery.sizeOf(context).width >= 720)
              Center(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: Tooltip(
                    message: session.username,
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 160),
                      child: Text(
                        session.username,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                ),
              ),
            IconButton(
              key: const Key('logoutButton'),
              tooltip: '退出登录',
              onPressed: _confirmLogout,
              icon: const Icon(Icons.logout),
            ),
          ],
        ),
        drawer: wide ? null : Drawer(child: SafeArea(child: nav)),
        body: Column(
          children: [
            if (auth.offline) const _OfflineBanner(key: Key('offlineBanner')),
            if (pptBusy && _activeId != 'ppt')
              Material(
                key: const Key('pptBackgroundBanner'),
                color: Theme.of(context).colorScheme.secondaryContainer,
                child: InkWell(
                  onTap: () => _jumpTo('ppt'),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 8,
                    ),
                    child: Row(
                      children: [
                        const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                        const SizedBox(width: 10),
                        const Expanded(child: Text('PPT 正在后台生成，点此返回查看进度')),
                        Icon(
                          Icons.chevron_right,
                          color: Theme.of(context)
                              .colorScheme
                              .onSecondaryContainer,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            Expanded(
              child: wide
                  ? Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        SizedBox(width: 260, child: nav),
                        const VerticalDivider(width: 1),
                        Expanded(child: content),
                      ],
                    )
                  : content,
            ),
          ],
        ),
      ),
    );
  }
}

/// Shown when the saved session could not be refreshed because the device is
/// offline. The app stays usable with the local session and retries on its own.
class _OfflineBanner extends StatelessWidget {
  const _OfflineBanner({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Material(
      color: theme.colorScheme.errorContainer,
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: Row(
            children: [
              Icon(
                Icons.cloud_off,
                size: 18,
                color: theme.colorScheme.onErrorContainer,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '网络不可用，正在后台重试，联网后会自动恢复',
                  style: TextStyle(
                    color: theme.colorScheme.onErrorContainer,
                    fontSize: 13,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
