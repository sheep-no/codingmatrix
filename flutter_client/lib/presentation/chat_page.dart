import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:file_picker/file_picker.dart';

import '../application/chat_controller.dart';
import '../application/auth_controller.dart';
import '../domain/models/chat_models.dart';
import '../domain/models/model_info.dart';
import '../infrastructure/model/model_client.dart';
import '../infrastructure/links/external_link_opener.dart';
import '../infrastructure/auth/cloud_auth_client.dart';
import '../infrastructure/chat/attachment_rules.dart';
import '../infrastructure/chat/chat_draft_store.dart';
import '../infrastructure/chat/chat_model_store.dart';
import '../utils/server_time.dart';
import 'account_overlays.dart';
import 'markdown_message.dart';
import 'model_service_hint.dart';
import 'shell_scaffold.dart';

class ChatPage extends ConsumerStatefulWidget {
  const ChatPage({super.key});

  @override
  ConsumerState<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends ConsumerState<ChatPage> {
  final _controller = TextEditingController();
  String? _draftOwner;
  late final ChatDraftStore _draftStore;
  late final ChatModelStore _modelStore;
  late final ChatSearchStore _searchStore;
  final _focusNode = FocusNode();
  bool _reasoning = false;
  bool _search = false;
  // Set once the persisted switch has been applied, so a restore landing after
  // the user has already tapped must not override their choice.
  bool _searchRestored = false;
  bool _searchTouched = false;
  // The account the composer currently reflects. Only an account change resets
  // to that account's own preferences; a server address change keeps the
  // in-memory switches.
  String? _activeOwner;
  static const _autoModel = '';
  String _modelKey = _autoModel;
  String _modelLabel = '自动选择';
  final List<PlatformFile> _attachments = [];
  bool _picking = false;
  bool _historyBusy = false;
  bool _dispatching = false;
  // True while a just-sent turn is still preparing (e.g. waiting for the
  // provider-key list). The controller has no message yet, so without this the
  // first send briefly falls back to the empty state before the bubble shows.
  bool _preparingSend = false;
  String? _attachmentError;
  // Persistent inline hint for an empty send. A transient SnackBar can be
  // hidden behind the shell/keyboard on device, so keep the reason visible
  // under the field until the user types something.
  bool _emptySendHint = false;
  int _sendVersion = 0;
  final _scrollController = ScrollController();
  // Whether the list should keep following new content. Set when a turn is
  // sent, cleared as soon as the user drags away from the bottom, restored
  // when the user scrolls back down. Deriving this from a live scroll position
  // instead lets a single large content update break following mid-stream.
  bool _stickToBottom = true;
  static const _stickThreshold = 48.0;

  @override
  void initState() {
    super.initState();
    _draftStore = ref.read(chatDraftStoreProvider);
    _modelStore = ref.read(chatModelStoreProvider);
    _searchStore = ref.read(chatSearchStoreProvider);
    _activeOwner = ref.read(authControllerProvider).session?.username;
    _restoreDraft();
    _restoreModelPreference();
    _restoreSearchPreference();
    _scheduleScrollToBottom();
  }

  @override
  void dispose() {
    _persistDraft();
    _controller.dispose();
    _focusNode.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  /// Restores the unsent text after the page is rebuilt, for example when a
  /// token expiry briefly replaced it with the login page.
  void _restoreDraft() {
    final username = ref.read(authControllerProvider).session?.username;
    _draftOwner = username;
    if (username == null) return;
    final draft = _draftStore.read(username);
    if (draft == null) return;
    _controller.value = TextEditingValue(
      text: draft,
      selection: TextSelection.collapsed(offset: draft.length),
    );
  }

  void _persistDraft() {
    final owner = _draftOwner;
    if (owner == null) return;
    _draftStore.save(owner, _controller.text);
  }

  /// Restores the last picked model across process restarts. Model availability
  /// can change, so a stale preference must never block the page from opening;
  /// failures simply fall back to auto selection.
  Future<void> _restoreModelPreference() async {
    try {
      final scope = _preferenceScope();
      if (scope == null) return;
      final preference = await _modelStore.read(scope);
      if (!mounted || preference == null || _modelKey.isNotEmpty) return;
      setState(() {
        _modelKey = preference.key;
        _modelLabel = preference.label;
      });
    } catch (_) {
      // SharedPreferences is unavailable in a bare widget test environment.
    }
  }

  Future<void> _restoreSearchPreference() async {
    try {
      final scope = _preferenceScope();
      if (scope == null) return;
      final enabled = await _searchStore.read(scope);
      if (!mounted || _searchRestored || _searchTouched || enabled == null) {
        return;
      }
      setState(() {
        _searchRestored = true;
        _search = enabled;
      });
    } catch (_) {
      // SharedPreferences is unavailable in a bare widget test environment.
    }
  }

  String? _preferenceScope() {
    final session = ref.read(authControllerProvider).session;
    if (session == null) return null;
    // Scope by account only: the base URL can change as the stored session is
    // restored, and including it would make a cold start read the wrong key
    // and silently fall back to auto selection.
    return session.username;
  }

  static bool _isImageFile(String name) {
    final dot = name.lastIndexOf('.');
    if (dot < 0) return false;
    const images = {'png', 'jpg', 'jpeg', 'gif', 'webp', 'bmp'};
    return images.contains(name.substring(dot + 1).toLowerCase());
  }

  void _scheduleScrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      _scrollController.jumpTo(_scrollController.position.maxScrollExtent);
    });
  }

  void _followNewContent(ChatState? previous, ChatState next) {
    if (previous == null) return;
    // Opening a saved conversation always lands on the latest turn.
    if (previous.loadingConversation && !next.loadingConversation) {
      _stickToBottom = true;
    }
    if (!_stickToBottom) return;
    _scheduleScrollToBottom();
  }

  bool _handleScrollNotification(ScrollNotification notification) {
    // Programmatic jumps and clamps must not look like a user gesture, or the
    // list would release its stick state on every streamed frame.
    final dragging = switch (notification) {
      ScrollStartNotification(:final dragDetails) => dragDetails != null,
      ScrollUpdateNotification(:final dragDetails) => dragDetails != null,
      _ => false,
    };
    if (dragging) {
      _stickToBottom = false;
    }
    if (notification is ScrollEndNotification ||
        notification is UserScrollNotification &&
            notification.direction == ScrollDirection.idle) {
      final metrics = notification.metrics;
      _stickToBottom =
          metrics.maxScrollExtent - metrics.pixels <= _stickThreshold;
    }
    return false;
  }

  void _resetDraft() {
    _sendVersion++;
    closeAccountOverlays(context);
    final previousOwner = _draftOwner;
    final nextOwner = ref.read(authControllerProvider).session?.username;
    if (nextOwner == null) {
      // Sign-out or token expiry: keep the unsent text under the same account
      // so signing back in restores it instead of silently discarding it.
      if (previousOwner != null) {
        _draftStore.save(previousOwner, _controller.text);
        _draftOwner = null;
      }
    } else if (nextOwner != previousOwner) {
      if (previousOwner != null) _draftStore.clear(previousOwner);
      _draftOwner = nextOwner;
    }
    _controller.clear();
    final ownerChanged = nextOwner != _activeOwner;
    _activeOwner = nextOwner;
    setState(() {
      _picking = false;
      _reasoning = false;
      if (ownerChanged) {
        _search = false;
        _modelKey = _autoModel;
        _modelLabel = '自动选择';
      }
      _attachments.clear();
      _attachmentError = null;
    });
    if (ownerChanged) {
      // The account switched: load that account's own persisted switches instead
      // of forcing the defaults.
      _searchRestored = false;
      _searchTouched = false;
      _restoreModelPreference();
      _restoreSearchPreference();
    }
  }

  // 草稿只属于当前会话：切换会话或新建会话时必须清掉输入文本与附件，
  // 否则上一会话未发送的内容会带进下一会话，可能误发。
  void _clearComposerDraft() {
    _controller.clear();
    final owner = _draftOwner;
    if (owner != null) _draftStore.clear(owner);
    if (_attachments.isEmpty) return;
    setState(() {
      _attachments.clear();
      _attachmentError = null;
    });
  }

  Future<void> _pickModel() async {
    if (ref.read(chatControllerProvider).loading) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('回复生成中，请稍后再切换模型')));
      return;
    }
    _focusNode.unfocus();
    final api = ref.read(authenticatedClientProvider);
    final choice = await showModalBottomSheet<_ModelChoice>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => _ModelPickerSheet(
        load: () => ModelClient(api).list(),
        selectedKey: _modelKey,
      ),
    );
    if (!mounted || choice == null) return;
    setState(() {
      _modelKey = choice.key;
      _modelLabel = choice.label;
    });
    try {
      final scope = _preferenceScope();
      if (scope == null) return;
      await _modelStore.save(
        scope,
        ChatModelPreference(key: choice.key, label: choice.label),
      );
    } catch (_) {
      // Losing the preference only affects the next launch.
    }
  }

  void _setSearch(bool value) {
    _searchTouched = true;
    _searchRestored = true;
    setState(() => _search = value);
    final scope = _preferenceScope();
    if (scope == null) return;
    unawaited(
      _searchStore.save(scope, value).catchError((Object _) {
        // The in-memory value still applies to this session.
      }),
    );
  }

  Future<void> _pickFiles() async {
    final version = _sendVersion;
    setState(() {
      _picking = true;
      _attachmentError = null;
    });
    try {
      final result = await FilePicker.platform.pickFiles(allowMultiple: true);
      if (!mounted || version != _sendVersion || result == null) return;
      setState(() {
        for (final file in result.files) {
          if (file.path == null || file.path!.isEmpty) {
            _attachmentError = '无法读取 ${file.name} 的本地路径，请重新选择文件';
            continue;
          }
          final rejection = validateAttachment(
            name: file.name,
            size: file.size,
          );
          if (rejection != null) {
            _attachmentError = rejection;
            continue;
          }
          // Reject a second copy of the same file so two identical chips
          // cannot be attached and uploaded twice.
          final duplicate = _attachments.any(
            (item) => item.name == file.name && item.size == file.size,
          );
          if (!duplicate) _attachments.add(file);
        }
      });
    } catch (error) {
      if (mounted && version == _sendVersion) {
        setState(() => _attachmentError = '文件选择失败：$error');
      }
    } finally {
      if (mounted && version == _sendVersion) setState(() => _picking = false);
    }
  }

  Future<void> _send() async {
    final text = _controller.text.trim();
    if (_picking || _dispatching || ref.read(chatControllerProvider).loading) {
      return;
    }
    if (text.isEmpty) {
      // 空输入不再静默无反应：给明确提示，并先收起键盘避免提示被遮挡。
      _focusNode.unfocus();
      setState(() => _emptySendHint = true);
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(const SnackBar(content: Text('请先输入消息内容')));
      return;
    }
    if (_emptySendHint) setState(() => _emptySendHint = false);
    _dispatching = true;
    setState(() => _preparingSend = true);
    // Clear and release focus as soon as the turn is accepted. Waiting for the
    // stream to finish lets the old draft mix with the next message.
    _controller.clear();
    final draftOwner = _draftOwner;
    if (draftOwner != null) _draftStore.clear(draftOwner);
    _focusNode.unfocus();
    try {
      await _dispatch(text);
    } finally {
      _dispatching = false;
      if (mounted) setState(() => _preparingSend = false);
    }
  }

  Future<void> _retryLast() async {
    final chat = ref.read(chatControllerProvider);
    if (chat.loading || _dispatching) return;
    String? lastUserText;
    for (final message in chat.messages.reversed) {
      if (message.fromUser) {
        lastUserText = message.text;
        break;
      }
    }
    if (lastUserText == null) return;
    _dispatching = true;
    setState(() => _preparingSend = true);
    try {
      await _dispatch(lastUserText, appendUser: false);
    } finally {
      _dispatching = false;
      if (mounted) setState(() => _preparingSend = false);
    }
  }

  /// Rebuilds the platform selection toolbar so a Chinese UI never shows the
  /// default English "Select all" and long-pressing a reply also offers the
  /// actions users expect on a chat message.
  Widget _assistantContextMenu(
    BuildContext context,
    EditableTextState editableTextState,
    ChatMessage message,
  ) {
    final selection = editableTextState.textEditingValue.selection;
    final anchors = editableTextState.contextMenuAnchors;
    final buttonItems = [
      if (!selection.isCollapsed)
        ContextMenuButtonItem(
          label: '复制',
          onPressed: () =>
              editableTextState.copySelection(SelectionChangedCause.toolbar),
        ),
      ContextMenuButtonItem(
        label: '复制全文',
        onPressed: () {
          editableTextState.hideToolbar();
          _copyAssistantText(message.text);
        },
      ),
      ContextMenuButtonItem(
        label: '全选',
        onPressed: () =>
            editableTextState.selectAll(SelectionChangedCause.toolbar),
      ),
      ContextMenuButtonItem(
        label: '重新生成',
        onPressed: () {
          editableTextState.hideToolbar();
          _regenerateFrom(message);
        },
      ),
      ContextMenuButtonItem(
        label: '引用',
        onPressed: () {
          editableTextState.hideToolbar();
          _quoteAssistantText(message.text);
        },
      ),
    ];
    // 用显式不透明、零阴影的容器承载菜单。系统默认工具栏使用带 elevation
    // 的 Material，首帧在部分设备上会先只画阴影，背景短暂透明。
    if (Theme.of(context).platform == TargetPlatform.android) {
      return TextSelectionToolbar(
        anchorAbove: anchors.primaryAnchor,
        anchorBelow: anchors.secondaryAnchor ?? anchors.primaryAnchor,
        toolbarBuilder: (context, child) => Material(
          key: const Key('assistantContextMenuSurface'),
          color: const Color(0xFF1F2430),
          surfaceTintColor: Colors.transparent,
          elevation: 0,
          borderRadius: BorderRadius.circular(14),
          clipBehavior: Clip.antiAlias,
          child: child,
        ),
        children: AdaptiveTextSelectionToolbar.getAdaptiveButtons(
          context,
          buttonItems,
        ).toList(),
      );
    }
    return AdaptiveTextSelectionToolbar.buttonItems(
      anchors: anchors,
      buttonItems: buttonItems,
    );
  }

  Future<void> _copyAssistantText(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        const SnackBar(content: Text('已复制全文'), duration: Duration(seconds: 2)),
      );
  }

  /// Regenerates from the selected reply onward. The user bubble is kept and
  /// only later messages are dropped, so the transcript still shows what was
  /// asked while a fresh answer replaces the old one.
  Future<void> _regenerateFrom(ChatMessage message) async {
    final chat = ref.read(chatControllerProvider);
    if (chat.loading || _dispatching) return;
    final index = chat.messages.indexOf(message);
    if (index < 0) return;
    var userIndex = index;
    while (userIndex >= 0 && !chat.messages[userIndex].fromUser) {
      userIndex--;
    }
    if (userIndex < 0) return;
    final prompt = chat.messages[userIndex].text;
    if (prompt.trim().isEmpty) return;
    ref.read(chatControllerProvider.notifier).truncateMessages(userIndex + 1);
    _dispatching = true;
    setState(() => _preparingSend = true);
    try {
      await _dispatch(prompt, appendUser: false);
    } finally {
      _dispatching = false;
      if (mounted) setState(() => _preparingSend = false);
    }
  }

  void _quoteAssistantText(String text) {
    final quote = text.trim();
    if (quote.isEmpty) return;
    final existing = _controller.text.trimRight();
    final prefix = existing.isEmpty ? '' : '$existing\n';
    final quoted = quote.split('\n').map((line) => '> $line').join('\n');
    final next = '$prefix$quoted\n\n';
    _controller.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: next.length),
    );
    _focusNode.requestFocus();
  }

  Future<void> _dispatch(String text, {bool appendUser = true}) async {
    final version = ++_sendVersion;
    // Sending a turn always means "show me the latest": re-arm following even
    // if the user had scrolled up while reading.
    _stickToBottom = true;
    setState(() => _attachmentError = null);
    // Move the composer attachment cards into the user bubble immediately so
    // they do not linger above the input while the turn is streaming (A131).
    final pendingAttachments = List<PlatformFile>.from(_attachments);
    if (appendUser && pendingAttachments.isNotEmpty) {
      setState(() => _attachments.clear());
    }
    final sending = ref
        .read(chatControllerProvider.notifier)
        .send(
          text,
          model: _modelKey.isEmpty ? null : _modelKey,
          reasoning: _reasoning,
          search: _search,
          filePaths: pendingAttachments.map((file) => file.path!).toList(),
          fileNames: pendingAttachments.map((file) => file.name).toList(),
          streaming: true,
          appendUser: appendUser,
        );
    // `send` records the user bubble synchronously before its first await, so
    // the pending fallback is no longer needed once it has been started.
    if (mounted && _preparingSend) setState(() => _preparingSend = false);
    await sending;
    if (!mounted || version != _sendVersion) return;
    final state = ref.read(chatControllerProvider);
    final preflightFailed =
        state.errorCode == 'attachment_upload_failed' ||
        state.errorCode == 'attachment_rejected';
    if (appendUser && preflightFailed) {
      // Pre-flight failures happen before the turn was accepted, so the
      // controller removed the optimistic bubble and the composer is empty.
      // Restore the text so the message is not lost.
      if (_controller.text.isEmpty) {
        _controller.value = TextEditingValue(
          text: text,
          selection: TextSelection.collapsed(offset: text.length),
        );
      }
      // Only a transient upload failure earns a retry with the same files.
      // A deterministic rejection (wrong type / too large) would fail again,
      // so leave the invalid attachment out and let the user pick another.
      if (state.errorCode == 'attachment_upload_failed' &&
          pendingAttachments.isNotEmpty &&
          _attachments.isEmpty) {
        setState(() => _attachments.addAll(pendingAttachments));
      }
    }
  }

  String _loadingLabel(ChatState chat) {
    if (chat.loadingConversation) return '正在加载历史会话…';
    if (chat.uploading) {
      final progress = chat.uploadProgress;
      if (progress == null) return '正在上传附件…';
      final percent = (progress * 100).clamp(0, 100).toStringAsFixed(0);
      return '正在上传附件… $percent%';
    }
    return switch (chat.stage) {
      'parsing' => '正在解析附件…',
      'searching' => '正在联网搜索…',
      'reasoning' => '深度推理中，模型正在思考…',
      'answering' => '正在生成回复…',
      _ => '正在接收回复…',
    };
  }

  Future<void> _openSource(ChatSource source) async {
    final link = source.url;
    if (link == null || link.isEmpty) return;
    final opened = await openExternalUrl(link);
    if (!opened && mounted) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(const SnackBar(content: Text('无法打开链接，已复制到剪贴板')));
    }
  }

  Widget _toggleChip({
    required Key key,
    required String label,
    required bool selected,
    required ValueChanged<bool>? onSelected,
  }) {
    return Semantics(
      key: key,
      container: true,
      button: true,
      enabled: onSelected != null,
      checked: selected,
      label: label,
      onTap: onSelected == null ? null : () => onSelected(!selected),
      child: ExcludeSemantics(
        child: FilterChip(
          label: Text(label),
          selected: selected,
          onSelected: onSelected,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(
      authControllerProvider.select((s) => s.session?.username),
      (_, __) => _resetDraft(),
    );
    ref.listen(apiBaseUrlProvider, (_, __) => _resetDraft());
    ref.listen(chatControllerProvider, _followNewContent);
    final chat = ref.watch(chatControllerProvider);
    // Pixel-class phones in landscape expose roughly 340 logical pixels of
    // height. The composer and model row would otherwise consume nearly all of
    // it and squeeze the message area to zero.
    final compact = MediaQuery.sizeOf(context).height < 480;
    final pendingReply =
        chat.loading &&
        !chat.loadingConversation &&
        (chat.messages.isEmpty ||
            chat.messages.last.fromUser ||
            // A reasoning-only bubble appears before the first answer token;
            // keep the stage indicator so the user still sees progress.
            chat.messages.last.text.trim().isEmpty);
    // A freshly sent turn can sit in provider-key preparation before the
    // controller records the user bubble. Keep showing the pending bubble so
    // the empty state does not flash back for a second or two.
    final showPendingReply = pendingReply || _preparingSend;
    final errorIndex = chat.messages.length;
    final pendingIndex = errorIndex + (chat.error == null ? 0 : 1);
    return ShellScaffold(
      title: '聊天',
      actions: [
        IconButton(
          key: const Key('newChatButton'),
          tooltip: '新会话',
          // Starting a new conversation during generation cancels the running
          // stream first, so the button never becomes a dead key. The confirm
          // step protects a reply the user might still want to keep.
          onPressed: chat.loading
              ? _confirmNewChatWhileGenerating
              : _startNewChat,
          icon: const Icon(Icons.add_comment_outlined),
        ),
        IconButton(
          key: const Key('chatHistoryButton'),
          tooltip: '历史会话',
          // Opening history is independent from the active stream: the sheet
          // loads its own list, so a running generation must not make the
          // button look unresponsive.
          onPressed: _historyBusy ? null : _showHistory,
          icon: const Icon(Icons.history),
        ),
      ],
      body: Column(
        children: [
          Expanded(
            child:
                chat.messages.isEmpty && chat.error == null && !_preparingSend
                ? _EmptyChatState(compact: compact)
                // With only one or two turns a top-aligned list leaves a large
                // blank block above the composer. Shrink-wrap those short
                // transcripts and anchor them to the bottom; long histories
                // keep the lazy scrolling list.
                : Align(
                    alignment: chat.messages.length < 3 && !showPendingReply
                        ? Alignment.bottomCenter
                        : Alignment.topCenter,
                    child: NotificationListener<ScrollNotification>(
                      onNotification: _handleScrollNotification,
                      child: ListView.builder(
                        key: const Key('chatMessageList'),
                        controller: _scrollController,
                        shrinkWrap:
                            chat.messages.length < 3 && !showPendingReply,
                        padding: const EdgeInsets.all(16),
                        itemCount:
                            chat.messages.length +
                            (chat.error == null ? 0 : 1) +
                            (showPendingReply ? 1 : 0),
                        itemBuilder: (context, index) {
                          if (chat.error != null && index == errorIndex) {
                            // Keep the error inside the scroll area so the composer
                            // stays above the software keyboard on short screens.
                            return Padding(
                              padding: const EdgeInsets.only(top: 12),
                              child: ModelServiceHint(
                                error: chat.error!,
                                code: chat.errorCode,
                                retryable: chat.retryable,
                                onRetry: _retryLast,
                              ),
                            );
                          }
                          if (showPendingReply && index == pendingIndex) {
                            return _PendingReplyBubble(
                              label: _loadingLabel(chat),
                              // Parsing a large image can take tens of seconds
                              // with no server progress events. A ticking elapsed
                              // time proves the app is still working.
                              showElapsed:
                                  chat.stage == 'parsing' && !chat.uploading,
                            );
                          }
                          final message = chat.messages[index];
                          final emptyAssistant =
                              !message.fromUser &&
                              message.text.trim().isEmpty &&
                              message.reasoning.trim().isEmpty &&
                              message.sources.isEmpty;
                          if (emptyAssistant) {
                            // Defensive: an assistant message with no body would
                            // otherwise render an empty Card and look like a
                            // blank circle bubble during the reasoning stage.
                            return const SizedBox.shrink();
                          }
                          // A reasoning-only assistant turn (common right after
                          // cancelling before the first answer token) should not
                          // paint an empty card outline around the reasoning
                          // tile; render the tile on its own.
                          final reasoningOnly =
                              !message.fromUser &&
                              message.text.trim().isEmpty &&
                              message.sources.isEmpty &&
                              message.reasoning.trim().isNotEmpty;
                          if (reasoningOnly) {
                            return Align(
                              alignment: Alignment.centerLeft,
                              child: ConstrainedBox(
                                constraints: const BoxConstraints(
                                  minWidth: 220,
                                  maxWidth: 720,
                                ),
                                child: _AssistantBubble(
                                  message: message,
                                  onOpenSource: _openSource,
                                  isStreaming:
                                      chat.loading &&
                                      index == chat.messages.length - 1,
                                ),
                              ),
                            );
                          }
                          final card = Card(
                            color: message.fromUser
                                ? Theme.of(context).colorScheme.primaryContainer
                                : null,
                            child: Padding(
                              padding: const EdgeInsets.all(12),
                              child: message.fromUser
                                  ? Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        if (message.text.isNotEmpty)
                                          SelectableText(message.text),
                                        if (message.attachments.isNotEmpty)
                                          Padding(
                                            padding: EdgeInsets.only(
                                              top: message.text.isEmpty ? 0 : 8,
                                            ),
                                            child: Wrap(
                                              spacing: 6,
                                              runSpacing: 6,
                                              children: message.attachments
                                                  .map(
                                                    (name) => Chip(
                                                      avatar: Icon(
                                                        message.attachmentStatus ==
                                                                ChatAttachmentStatus
                                                                    .cancelled
                                                            ? Icons
                                                                  .cancel_outlined
                                                            : Icons.attach_file,
                                                        size: 16,
                                                      ),
                                                      label: Text(
                                                        message.attachmentStatus ==
                                                                ChatAttachmentStatus
                                                                    .cancelled
                                                            ? '$name（未上传完成）'
                                                            : name,
                                                      ),
                                                    ),
                                                  )
                                                  .toList(),
                                            ),
                                          ),
                                      ],
                                    )
                                  : _AssistantBubble(
                                      message: message,
                                      onOpenSource: _openSource,
                                      contextMenuBuilder:
                                          (menuContext, state) =>
                                              _assistantContextMenu(
                                                menuContext,
                                                state,
                                                message,
                                              ),
                                      isStreaming:
                                          chat.loading &&
                                          index == chat.messages.length - 1,
                                    ),
                            ),
                          );
                          return Align(
                            alignment: message.fromUser
                                ? Alignment.centerRight
                                : Alignment.centerLeft,
                            // Keep a readable measure on tablets: a full-width
                            // 800px bubble produces very long lines. The minimum
                            // stops a one-line answer from shrinking to a strip.
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(
                                minWidth: 220,
                                maxWidth: 720,
                              ),
                              child: card,
                            ),
                          );
                        },
                      ),
                    ),
                  ),
          ),
          if (_attachmentError != null)
            Text(
              _attachmentError!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          if (chat.loadingConversation) Text(_loadingLabel(chat)),
          if (chat.cancelled)
            Text(
              chat.cancelledDuringUpload
                  ? '已取消，附件未上传完成'
                  : chat.cancelledWithContent
                  ? '已取消，已接收的内容已保留'
                  : '已取消，未收到回复内容',
            ),
          if (_attachments.isNotEmpty)
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 120),
              child: SingleChildScrollView(
                child: Wrap(
                  spacing: 8,
                  children: _attachments
                      .map(
                        (file) => InputChip(
                          label: Text(file.name),
                          onDeleted: chat.loading
                              ? null
                              : () => setState(() => _attachments.remove(file)),
                        ),
                      )
                      .toList(),
                ),
              ),
            ),
          if (_attachments.any((file) => _isImageFile(file.name)))
            Padding(
              padding: const EdgeInsets.only(top: 4, left: 4, right: 4),
              child: Row(
                children: [
                  Icon(
                    Icons.image_outlined,
                    size: 14,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 4),
                  Expanded(
                    child: Text(
                      '图片会先由视觉模型解析，再作为参考交给当前模型',
                      style: TextStyle(
                        fontSize: 11,
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          Padding(
            padding: EdgeInsets.symmetric(
              horizontal: compact ? 8 : 16,
              // Bottom is matched by the model row below so the composer,
              // model picker and chips share one 12px rhythm.
              vertical: compact ? 4 : 12,
            ),
            child: Row(
              children: [
                IconButton(
                  key: const Key('chatAttachButton'),
                  tooltip: '添加附件',
                  onPressed: chat.loading || _picking ? null : _pickFiles,
                  icon: const Icon(Icons.attach_file),
                  visualDensity: compact ? VisualDensity.compact : null,
                  constraints: compact
                      ? const BoxConstraints(minWidth: 40, minHeight: 40)
                      : null,
                ),
                Expanded(
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: chat.loading ? null : _focusNode.requestFocus,
                    child: TextField(
                      key: const Key('chatPromptField'),
                      controller: _controller,
                      focusNode: _focusNode,
                      enabled: !chat.loading,
                      minLines: 1,
                      maxLines: compact ? 2 : 4,
                      onSubmitted: (_) => _send(),
                      onChanged: (value) {
                        final owner = _draftOwner;
                        if (owner != null) {
                          _draftStore.save(owner, value);
                        }
                        if (_emptySendHint && value.trim().isNotEmpty) {
                          setState(() => _emptySendHint = false);
                        }
                      },
                      decoration: InputDecoration(
                        labelText: '输入消息',
                        errorText: _emptySendHint ? '请先输入消息内容' : null,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                ValueListenableBuilder<TextEditingValue>(
                  valueListenable: _controller,
                  builder: (context, value, child) {
                    // 空输入时置灰，但仍可点击以给出「请先输入消息内容」。
                    final dim =
                        value.text.trim().isEmpty && !chat.loading && !_picking;
                    return Opacity(opacity: dim ? 0.5 : 1, child: child);
                  },
                  child: IconButton(
                    key: const Key('chatSendButton'),
                    tooltip: chat.loading ? '取消发送' : '发送',
                    onPressed: chat.loading
                        ? () {
                            _sendVersion++;
                            ref.read(chatControllerProvider.notifier).cancel();
                          }
                        : _picking
                        ? null
                        : _send,
                    icon: Icon(chat.loading ? Icons.stop : Icons.send),
                  ),
                ),
              ],
            ),
          ),
          SafeArea(
            top: false,
            child: Padding(
              padding: EdgeInsets.fromLTRB(
                16,
                compact ? 4 : 12,
                16,
                compact ? 4 : 12,
              ),
              child: Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  SizedBox(
                    width: 210,
                    child: Material(
                      color: Colors.transparent,
                      child: InkWell(
                        key: const Key('chatModelField'),
                        borderRadius: BorderRadius.circular(4),
                        onTap: _pickModel,
                        child: InputDecorator(
                          decoration: const InputDecoration(
                            labelText: '模型（可选）',
                            isDense: true,
                            border: OutlineInputBorder(),
                            suffixIcon: Icon(Icons.arrow_drop_down),
                          ),
                          child: Text(
                            _modelLabel,
                            key: const Key('chatModelLabel'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ),
                    ),
                  ),
                  _toggleChip(
                    key: const Key('reasoningToggle'),
                    label: '深度推理',
                    selected: _reasoning,
                    onSelected: chat.loading
                        ? null
                        : (value) => setState(() => _reasoning = value),
                  ),
                  _toggleChip(
                    key: const Key('searchToggle'),
                    label: '联网搜索',
                    selected: _search,
                    onSelected: chat.loading ? null : _setSearch,
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _showHistory() async {
    if (_historyBusy) return;
    // The sheet is a bottom modal, so an open software keyboard pushes it up
    // and can make the first tap look ignored. Dismiss the keyboard first.
    _focusNode.unfocus();
    FocusManager.instance.primaryFocus?.unfocus();
    // Capture the notifier and the cached list before opening: the sheet
    // builder can run after this page is disposed (for example when the user
    // navigates away while it is animating in), and touching `ref` then is an
    // error.
    final controller = ref.read(chatControllerProvider.notifier);
    final cached = ref.read(chatControllerProvider).history;
    setState(() => _historyBusy = true);
    try {
      // Open immediately with the cached list and let the sheet refresh itself.
      // Waiting for the request first left the button unresponsive for several
      // seconds and made users tap it twice.
      await showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        // In landscape a tall sheet can reach under the status bar. Use the
        // safe area so the header and close button stay reachable.
        useSafeArea: true,
        builder: (_) => _HistorySheet(
          initialItems: cached,
          onOpen: (item) async {
            // The sheet pop awaits this callback; the page may be gone by then.
            _clearComposerDraftWhenMounted();
            await controller.loadConversation(item);
          },
        ),
      );
    } finally {
      if (mounted) setState(() => _historyBusy = false);
    }
  }

  void _startNewChat() {
    _sendVersion++;
    _clearComposerDraft();
    ref.read(chatControllerProvider.notifier).reset();
  }

  Future<void> _confirmNewChatWhileGenerating() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const Key('newChatWhileGeneratingDialog'),
        title: const Text('停止生成并新建会话？'),
        content: const Text('当前回复尚未完成，新建会话会停止正在进行的生成。'),
        actions: [
          TextButton(
            key: const Key('newChatKeepGeneratingButton'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('继续生成'),
          ),
          FilledButton(
            key: const Key('newChatStopAndCreateButton'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('停止并新建'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    ref.read(chatControllerProvider.notifier).cancel();
    _startNewChat();
  }

  void _clearComposerDraftWhenMounted() {
    if (!mounted) return;
    _clearComposerDraft();
  }
}

class _RenameDialog extends StatefulWidget {
  const _RenameDialog({required this.initialTitle});

  final String initialTitle;

  @override
  State<_RenameDialog> createState() => _RenameDialogState();
}

class _RenameDialogState extends State<_RenameDialog> {
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialTitle);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('重命名会话'),
      content: TextField(
        controller: _controller,
        autofocus: true,
        maxLength: 100,
        decoration: const InputDecoration(labelText: '会话标题'),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, _controller.text.trim()),
          child: const Text('保存'),
        ),
      ],
    );
  }
}

class _HistorySheet extends ConsumerStatefulWidget {
  const _HistorySheet({required this.initialItems, required this.onOpen});

  final List<ChatHistoryItem> initialItems;
  final Future<void> Function(ChatHistoryItem item) onOpen;

  @override
  ConsumerState<_HistorySheet> createState() => _HistorySheetState();
}

class _HistorySheetState extends ConsumerState<_HistorySheet> {
  late List<ChatHistoryItem> _items;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _items = widget.initialItems;
    Future.microtask(_reload);
  }

  Future<void> _reload() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final failure = await ref
          .read(chatControllerProvider.notifier)
          .loadHistory();
      if (!mounted) return;
      setState(() {
        _items = ref.read(chatControllerProvider).history;
        _busy = false;
        _error = failure;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = '$error';
      });
    }
  }

  Future<void> _rename(ChatHistoryItem item) async {
    final title = await showDialog<String>(
      context: context,
      builder: (_) => _RenameDialog(initialTitle: item.title),
    );
    if (title == null || title.isEmpty || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await ref
          .read(authenticatedClientProvider)
          .requestJson(
            '/api/v1/conversations/${item.id}',
            method: 'PATCH',
            body: {'title': title},
          );
      if (!mounted) return;
      // Show the new title immediately. Refetching the whole list used to leave
      // the old title on screen for ~10 seconds behind a progress bar.
      ref.read(chatControllerProvider.notifier).renameHistory(item.id, title);
      setState(() {
        _items = [
          for (final entry in _items)
            if (entry.id == item.id) entry.copyWith(title: title) else entry,
        ];
        _busy = false;
        _error = null;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = '重命名失败：$error';
      });
    }
  }

  Future<void> _delete(ChatHistoryItem item) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('删除会话'),
        content: Text('确认删除「${item.title}」吗？删除后无法恢复。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await ref
          .read(authenticatedClientProvider)
          .requestJson('/api/v1/conversations/${item.id}', method: 'DELETE');
      if (!mounted) return;
      _markDeleted(item);
    } catch (error) {
      if (!mounted) return;
      final statusCode = error is CloudAuthException ? error.statusCode : null;
      // The record is already gone on the server, so the local row should go
      // too instead of showing a misleading failure on a stale list.
      if (statusCode == 404) {
        _markDeleted(item);
        return;
      }
      // A mutation response can be lost after the server committed (for
      // example a 20s client timeout). Reload once to confirm whether the
      // conversation still exists before reporting failure.
      if (await _reconcileDeleted(item)) {
        if (!mounted) return;
        _markDeleted(item);
        return;
      }
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = '删除失败：$error';
      });
    }
  }

  Future<bool> _reconcileDeleted(ChatHistoryItem item) async {
    await ref.read(chatControllerProvider.notifier).loadHistory();
    if (!mounted) return false;
    final history = ref.read(chatControllerProvider).history;
    if (history.any((entry) => entry.id == item.id)) return false;
    setState(() {
      _items = history;
    });
    return true;
  }

  void _markDeleted(ChatHistoryItem item) {
    ref.read(chatControllerProvider.notifier).removeHistory(item.id);
    setState(() {
      _items = _items.where((entry) => entry.id != item.id).toList();
      _busy = false;
      _error = null;
    });
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        const SnackBar(content: Text('会话已删除'), duration: Duration(seconds: 2)),
      );
  }

  Future<void> _showActions(ChatHistoryItem item) async {
    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              title: Text(
                item.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            const Divider(height: 1),
            ListTile(
              leading: const Icon(Icons.edit_outlined),
              title: const Text('重命名'),
              onTap: () => Navigator.pop(sheetContext, 'rename'),
            ),
            ListTile(
              leading: const Icon(Icons.delete_outline),
              title: const Text('删除'),
              onTap: () => Navigator.pop(sheetContext, 'delete'),
            ),
          ],
        ),
      ),
    );
    if (!mounted) return;
    if (action == 'rename') await _rename(item);
    if (action == 'delete') await _delete(item);
  }

  String _subtitle(ChatHistoryItem item) {
    final parts = <String>[
      if (item.messageCount > 0) '${item.messageCount} 条消息',
      _historyTime(item.createdAt),
    ];
    return parts.join(' · ');
  }

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * 0.8,
      ),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              title: const Text('历史会话'),
              trailing: IconButton(
                tooltip: '关闭',
                onPressed: () => Navigator.pop(context),
                icon: const Icon(Icons.close),
              ),
            ),
            const Divider(height: 1),
            if (_error != null)
              ListTile(
                title: Text(_error!),
                titleTextStyle: TextStyle(
                  color: Theme.of(context).colorScheme.error,
                ),
              ),
            if (_busy) const LinearProgressIndicator(),
            Flexible(
              child: _items.isEmpty
                  ? ListTile(title: Text(_busy ? '正在加载历史会话…' : '暂无历史会话'))
                  : ListView.builder(
                      shrinkWrap: true,
                      itemCount: _items.length,
                      itemBuilder: (context, index) {
                        final item = _items[index];
                        return ListTile(
                          title: Text(
                            item.title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(
                            _subtitle(item),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          trailing: PopupMenuButton<String>(
                            tooltip: '会话操作',
                            onSelected: (value) {
                              if (value == 'rename') _rename(item);
                              if (value == 'delete') _delete(item);
                            },
                            itemBuilder: (_) => const [
                              PopupMenuItem(
                                value: 'rename',
                                child: Text('重命名'),
                              ),
                              PopupMenuItem(value: 'delete', child: Text('删除')),
                            ],
                          ),
                          onTap: () async {
                            Navigator.pop(context);
                            await widget.onOpen(item);
                          },
                          onLongPress: () => _showActions(item),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

String _historyTime(String? raw) {
  final local = parseServerTime(raw);
  if (local == null) return '时间未知';
  String two(int part) => part.toString().padLeft(2, '0');
  return '${local.year}-${two(local.month)}-${two(local.day)} '
      '${two(local.hour)}:${two(local.minute)}';
}

class _ModelChoice {
  const _ModelChoice(this.key, this.label);

  final String key;
  final String label;
}

class _ModelPickerSheet extends StatefulWidget {
  const _ModelPickerSheet({required this.load, required this.selectedKey});

  final Future<List<ModelInfo>> Function() load;
  final String selectedKey;

  @override
  State<_ModelPickerSheet> createState() => _ModelPickerSheetState();
}

class _ModelPickerSheetState extends State<_ModelPickerSheet> {
  List<ModelInfo> _models = const [];
  bool _loading = true;
  String? _error;
  int _epoch = 0;

  @override
  void initState() {
    super.initState();
    Future.microtask(_fetch);
  }

  Future<void> _fetch() async {
    final epoch = ++_epoch;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final models = await widget.load();
      if (!mounted || epoch != _epoch) return;
      setState(() {
        _models = [
          for (final model in models)
            if (model.capabilities.contains('text') &&
                model.modelKey.isNotEmpty)
              model,
        ];
        _loading = false;
      });
    } catch (error) {
      if (!mounted || epoch != _epoch) return;
      setState(() {
        _models = const [];
        _loading = false;
        _error = '$error';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.65,
        ),
        child: ListView(
          shrinkWrap: true,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
              child: Text('选择模型', style: theme.textTheme.titleMedium),
            ),
            if (_loading)
              const ListTile(
                key: Key('chatModelLoading'),
                leading: SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                title: Text('正在加载模型列表'),
                subtitle: Text('加载完成后即可选择'),
              )
            else if (_error != null) ...[
              ListTile(
                key: const Key('chatModelError'),
                leading: Icon(
                  Icons.error_outline,
                  color: theme.colorScheme.error,
                ),
                title: const Text('模型列表加载失败'),
                subtitle: Text(
                  _error!,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: FilledButton.icon(
                    key: const Key('chatModelReload'),
                    onPressed: _fetch,
                    icon: const Icon(Icons.refresh),
                    label: const Text('重新加载'),
                  ),
                ),
              ),
            ] else ...[
              ListTile(
                key: const Key('chatModelOptionAuto'),
                leading: Icon(
                  widget.selectedKey.isEmpty
                      ? Icons.check_circle
                      : Icons.radio_button_unchecked,
                ),
                title: const Text('自动选择'),
                subtitle: const Text('由服务端选择当前可用模型'),
                onTap: () =>
                    Navigator.pop(context, const _ModelChoice('', '自动选择')),
              ),
              for (final model in _models)
                ListTile(
                  key: Key('chatModelOption_${model.id}'),
                  leading: Icon(
                    widget.selectedKey == model.modelKey
                        ? Icons.check_circle
                        : Icons.radio_button_unchecked,
                  ),
                  title: Text(model.name),
                  subtitle: model.description.isEmpty
                      ? null
                      : Text(
                          model.description,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                  onTap: () => Navigator.pop(
                    context,
                    _ModelChoice(model.modelKey, model.name),
                  ),
                ),
              if (_models.isEmpty)
                const ListTile(
                  leading: Icon(Icons.info_outline),
                  title: Text('暂无可用文本模型'),
                  subtitle: Text('可继续使用自动选择'),
                ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Assistant reply with an optional collapsible reasoning block and a
/// reference-sources list, mirroring the Web client's message layout.
class _AssistantBubble extends StatelessWidget {
  const _AssistantBubble({
    required this.message,
    required this.onOpenSource,
    this.contextMenuBuilder,
    this.isStreaming = false,
  });

  final ChatMessage message;
  final Future<void> Function(ChatSource source) onOpenSource;
  final EditableTextContextMenuBuilder? contextMenuBuilder;
  final bool isStreaming;

  @override
  Widget build(BuildContext context) {
    final reasoning = message.reasoning.trim();
    final hasText = message.text.trim().isNotEmpty;
    final sources = message.sources;
    final model = message.model.trim();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (reasoning.isNotEmpty)
          _ReasoningSection(content: reasoning, isStreaming: isStreaming),
        if (hasText)
          MarkdownMessage(message.text, contextMenuBuilder: contextMenuBuilder),
        if (sources.isNotEmpty)
          _SourcesSection(sources: sources, onOpenSource: onOpenSource),
        if (model.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              model,
              key: const Key('chatMessageModel'),
              style: TextStyle(
                fontSize: 11,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ),
      ],
    );
  }
}

class _ReasoningSection extends StatelessWidget {
  const _ReasoningSection({required this.content, this.isStreaming = false});

  final String content;
  final bool isStreaming;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.only(left: 12),
      decoration: BoxDecoration(
        border: Border(left: BorderSide(color: colors.primary, width: 2)),
      ),
      child: Theme(
        data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
        child: ExpansionTile(
          // Streaming keeps the block open; once the turn ends the key changes
          // so it collapses by default, while a user's manual toggle sticks.
          key: ValueKey('chatReasoningSection-$isStreaming'),
          initiallyExpanded: isStreaming,
          tilePadding: EdgeInsets.zero,
          childrenPadding: const EdgeInsets.only(bottom: 8),
          dense: true,
          leading: Icon(Icons.info_outline, size: 16, color: colors.primary),
          title: Text(
            isStreaming ? '正在思考...' : '深度思考过程',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: colors.onSurfaceVariant,
            ),
          ),
          children: [
            Align(
              alignment: Alignment.centerLeft,
              child: MarkdownMessage(
                content,
                style: TextStyle(fontSize: 13, color: colors.onSurfaceVariant),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SourcesSection extends StatelessWidget {
  const _SourcesSection({required this.sources, required this.onOpenSource});

  final List<ChatSource> sources;
  final Future<void> Function(ChatSource source) onOpenSource;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    // Attachments are user-supplied files, not web citations. Grouping them
    // separately keeps a file-only answer from reading like a web search and
    // makes a mixed answer unambiguous.
    final files = [
      for (final s in sources)
        if (s.isFile) s,
    ];
    final web = [
      for (final s in sources)
        if (!s.isFile) s,
    ];
    final String title;
    if (web.isEmpty) {
      title = '参考附件 ${files.length}';
    } else if (files.isEmpty) {
      title = '参考来源 ${web.length}';
    } else {
      title = '参考来源 ${web.length} · 附件 ${files.length}';
    }
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Theme(
        data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
        child: ExpansionTile(
          key: const Key('chatSourcesSection'),
          initiallyExpanded: false,
          tilePadding: EdgeInsets.zero,
          childrenPadding: EdgeInsets.zero,
          dense: true,
          title: Text(
            title,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: colors.onSurfaceVariant,
            ),
          ),
          children: [
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (files.isNotEmpty)
                  _SourceGroup(
                    key: const Key('chatSourceFiles'),
                    label: '附件',
                    sources: files,
                    onOpenSource: onOpenSource,
                  ),
                if (web.isNotEmpty)
                  _SourceGroup(
                    key: const Key('chatSourceWeb'),
                    label: '网页',
                    sources: web,
                    onOpenSource: onOpenSource,
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _SourceGroup extends StatelessWidget {
  const _SourceGroup({
    super.key,
    required this.label,
    required this.sources,
    required this.onOpenSource,
  });

  final String label;
  final List<ChatSource> sources;
  final Future<void> Function(ChatSource source) onOpenSource;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '$label · ${sources.length}',
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              color: colors.onSurfaceVariant,
            ),
          ),
          for (final source in sources)
            _SourceTile(source: source, onOpenSource: onOpenSource),
        ],
      ),
    );
  }
}

class _SourceTile extends StatelessWidget {
  const _SourceTile({required this.source, required this.onOpenSource});

  final ChatSource source;
  final Future<void> Function(ChatSource source) onOpenSource;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final isFile = source.isFile;
    final title = source.title.isEmpty ? (source.url ?? '来源') : source.title;
    final tile = Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            decoration: BoxDecoration(
              color: colors.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(4),
            ),
            child: Text(
              isFile ? '附件' : '网页',
              style: TextStyle(fontSize: 11, color: colors.onSurfaceVariant),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 13,
                    color: isFile ? colors.onSurface : colors.primary,
                    decoration: isFile
                        ? TextDecoration.none
                        : TextDecoration.underline,
                  ),
                ),
                if (source.snippet != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      source.snippet!,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
    if (isFile) return tile;
    return InkWell(onTap: () => onOpenSource(source), child: tile);
  }
}

class _PendingReplyBubble extends StatefulWidget {
  const _PendingReplyBubble({required this.label, this.showElapsed = false});

  final String label;
  final bool showElapsed;

  @override
  State<_PendingReplyBubble> createState() => _PendingReplyBubbleState();
}

class _PendingReplyBubbleState extends State<_PendingReplyBubble> {
  Timer? _ticker;
  int _elapsedSeconds = 0;

  @override
  void initState() {
    super.initState();
    _syncTicker();
  }

  @override
  void didUpdateWidget(_PendingReplyBubble oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.showElapsed != widget.showElapsed) {
      _syncTicker();
    }
  }

  void _syncTicker() {
    if (widget.showElapsed) {
      _ticker ??= Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() => _elapsedSeconds++);
      });
    } else {
      _ticker?.cancel();
      _ticker = null;
    }
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final label = widget.showElapsed && _elapsedSeconds > 0
        ? '${widget.label} 已用 $_elapsedSeconds 秒'
        : widget.label;
    return Align(
      alignment: Alignment.centerLeft,
      child: Card(
        key: const Key('chatPendingBubble'),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              TweenAnimationBuilder<double>(
                tween: Tween(begin: 0, end: 1),
                duration: const Duration(milliseconds: 250),
                builder: (context, value, child) =>
                    Opacity(opacity: value, child: child),
                child: const Icon(Icons.more_horiz, size: 18),
              ),
              const SizedBox(width: 12),
              Text(label),
            ],
          ),
        ),
      ),
    );
  }
}

class _EmptyChatState extends StatelessWidget {
  const _EmptyChatState({this.compact = false});

  final bool compact;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return LayoutBuilder(
      builder: (context, constraints) {
        // In landscape the message area is only ~90 logical pixels tall. Use a
        // smaller icon and typography so the guidance still fits instead of
        // being clipped into an apparently blank area.
        final tight = compact || constraints.maxHeight < 200;
        return SingleChildScrollView(
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: constraints.maxHeight),
            child: Center(
              child: Padding(
                key: const Key('chatEmptyState'),
                padding: EdgeInsets.all(tight ? 12 : 24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.chat_bubble_outline,
                      size: tight ? 28 : 48,
                      color: colors.primary,
                    ),
                    SizedBox(height: tight ? 8 : 16),
                    Text(
                      '开始新的对话',
                      style: tight
                          ? Theme.of(context).textTheme.bodyLarge
                          : Theme.of(context).textTheme.titleMedium,
                    ),
                    SizedBox(height: tight ? 4 : 8),
                    Text(
                      tight ? '输入问题或上传附件开始对话' : '输入问题或上传附件，Agent 会在这里回复。',
                      textAlign: TextAlign.center,
                      style: tight
                          ? Theme.of(context).textTheme.bodySmall
                          : Theme.of(context).textTheme.bodyMedium,
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
