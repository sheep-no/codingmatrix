// ignore_for_file: curly_braces_in_flow_control_structures
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:file_picker/file_picker.dart';

import '../application/auth_controller.dart';
import '../application/image_generation_controller.dart';
import '../application/provider_key_controller.dart';
import '../domain/models/image_generation.dart';
import '../infrastructure/export/downloads_saver.dart';
import '../infrastructure/share/file_sharer.dart';
import 'provider_settings_page.dart';
import 'saved_file_actions.dart';
import 'shell_scaffold.dart';

const _shortcutPrompts = {
  'avatar': '可爱的动漫风格头像',
  'landscape': '宁静的自然风景',
  'icon': '简洁现代的应用图标',
};

class ImageGenerationPage extends ConsumerStatefulWidget {
  const ImageGenerationPage({super.key});
  @override
  ConsumerState<ImageGenerationPage> createState() =>
      _ImageGenerationPageState();
}

class _ImageGenerationPageState extends ConsumerState<ImageGenerationPage> {
  final prompt = TextEditingController();
  final promptFocus = FocusNode();
  final negative = TextEditingController();
  final seed = TextEditingController();
  final form = GlobalKey<FormState>();
  final scroll = ScrollController();
  final resultsKey = GlobalKey();
  int size = 1024, count = 1;
  String? referencePath;
  String? maskPath;
  double steps = 49, guidance = 7.5;
  bool picking = false;
  // Only an explicit empty-prompt attempt should turn the field red. A failed
  // shortcut request used to inherit a previous validation error and looked
  // like the prompt itself was invalid.
  bool _promptError = false;
  String? _saveNotice;
  int _epoch = 0;
  @override
  void initState() {
    super.initState();
    _loadProviders();
    // 空态置灰需要随输入实时更新；仅监听 prompt 文本变化重建页面，不动其它字段。
    prompt.addListener(_onPromptChanged);
  }

  void _onPromptChanged() {
    if (!mounted) return;
    setState(() {
      if (_promptError && prompt.text.trim().isNotEmpty) _promptError = false;
    });
  }

  void _loadProviders() {
    Future.microtask(() {
      if (mounted) ref.read(providerKeyControllerProvider.notifier).load();
    });
  }

  @override
  void dispose() {
    prompt.removeListener(_onPromptChanged);
    prompt.dispose();
    promptFocus.dispose();
    negative.dispose();
    seed.dispose();
    scroll.dispose();
    super.dispose();
  }

  // Drops the previous account's draft inputs (text, picked local files and
  // generation parameters) so nothing carries into the new account.
  void _resetAccount() {
    // Drop any in-flight pick so its late result cannot land in the next
    // account's draft.
    _epoch++;
    prompt.clear();
    negative.clear();
    seed.clear();
    _promptError = false;
    _saveNotice = null;
    setState(() {
      picking = false;
      referencePath = null;
      maskPath = null;
      size = 1024;
      count = 1;
      steps = 49;
      guidance = 7.5;
    });
    _loadProviders();
  }

  Future<void> pickImage({required bool mask}) async {
    if (picking) return;
    final epoch = _epoch;
    setState(() => picking = true);
    String? path;
    try {
      final picked = await FilePicker.platform.pickFiles(type: FileType.image);
      path = picked?.files.single.path;
    } catch (e) {
      if (mounted && epoch == _epoch)
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('选择图片失败：$e')));
      if (mounted && epoch == _epoch) setState(() => picking = false);
      return;
    }
    if (!mounted || epoch != _epoch) return;
    setState(() => picking = false);
    if (path != null && mounted && epoch == _epoch)
      setState(() => mask ? maskPath = path : referencePath = path);
  }

  Widget _accessibleSlider({
    required Key key,
    required String label,
    required double value,
    required String valueLabel,
    required double min,
    required double max,
    required int divisions,
    required double step,
    required String Function(double value) format,
    required ValueChanged<double>? onChanged,
  }) {
    final increased = (value + step).clamp(min, max).toDouble();
    final decreased = (value - step).clamp(min, max).toDouble();
    return Semantics(
      key: key,
      label: label,
      value: valueLabel,
      slider: true,
      increasedValue: format(increased),
      decreasedValue: format(decreased),
      onIncrease: onChanged == null ? null : () => onChanged(increased),
      onDecrease: onChanged == null ? null : () => onChanged(decreased),
      child: ExcludeSemantics(
        child: SliderTheme(
          data: SliderTheme.of(context)
              .copyWith(tickMarkShape: SliderTickMarkShape.noTickMark),
          child: Slider(
            value: value,
            min: min,
            max: max,
            divisions: divisions,
            label: valueLabel,
            onChanged: onChanged,
          ),
        ),
      ),
    );
  }

  /// Wraps a slider in a titled, bordered card so it is obvious where one
  /// control ends and the next begins, and never looks like a bare purple bar
  /// that could be a progress indicator.
  Widget _sliderGroup({
    required IconData icon,
    required String title,
    required String valueLabel,
    required String range,
    required Widget child,
  }) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 4),
      decoration: BoxDecoration(
        border: Border.all(color: theme.colorScheme.outlineVariant),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 16, color: theme.colorScheme.primary),
              const SizedBox(width: 6),
              Expanded(
                child: Text(title, style: theme.textTheme.titleSmall),
              ),
              Text(
                valueLabel,
                style: theme.textTheme.titleSmall?.copyWith(
                  color: theme.colorScheme.primary,
                ),
              ),
            ],
          ),
          Text(range, style: theme.textTheme.bodySmall),
          child,
        ],
      ),
    );
  }

  void _selectionHint(String message) {
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: Text(message),
        duration: const Duration(milliseconds: 1200),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  // Each shortcut fills the description with a preset so the user can review or
  // tweak it before submitting. Tapping a chip must not fire a request on its
  // own; generation stays an explicit action via the 生成图片 button.
  void _runShortcut(String mode) {
    // Only fill an empty description; keep whatever the user already typed.
    if (prompt.text.trim().isEmpty) {
      final preset = _shortcutPrompts[mode]!;
      prompt.text = preset;
      prompt.selection = TextSelection.collapsed(offset: preset.length);
      if (_promptError) setState(() => _promptError = false);
    }
    promptFocus.requestFocus();
  }

  Future<void> _saveToDownloads(int index) async {
    await ref.read(imageGenerationControllerProvider.notifier).save(index);
    if (!mounted) return;
    final images = ref.read(imageGenerationControllerProvider).images;
    final path = index < images.length ? images[index].savedPath : null;
    if (path == null) return;
    final name = path.split(RegExp(r'[\\/]')).last;
    final mimeType = name.endsWith('.jpg')
        ? 'image/jpeg'
        : name.endsWith('.webp')
        ? 'image/webp'
        : 'image/png';
    final saver = ref.read(downloadsSaverProvider);
    DownloadsSaveResult? saved;
    if (saver.isSupported) {
      try {
        saved = await saver.save(path, fileName: name, mimeType: mimeType);
      } catch (_) {
        saved = null;
      }
    }
    if (!mounted) return;
    // Inline feedback instead of a floating SnackBar: the SnackBar covered the
    // result card's buttons, so the first tap on "导出到..." landed on the
    // SnackBar and only the second one reached the button.
    setState(() {
      _saveNotice = saved == null
          ? '已保存到应用文档，可用“导出到...”选择位置'
          : saved.overwritten
          ? '已覆盖同名文件 Download/${saved.fileName}'
          : '已保存到 Download/${saved.fileName}';
    });
    // MediaStore 写入失败时退回系统分享面板，让用户仍能把文件落到相册/下载目录，
    // 与工作流产物的保存行为保持一致；分享失败不影响应用内副本。
    if (saved == null) {
      try {
        ref.read(fileSharerProvider).share(path, subject: name).ignore();
      } catch (_) {
        // 分享不可用时应用内副本仍然存在。
      }
    }
  }

  void _submit() {
    final keyState = ref.read(providerKeyControllerProvider);
    final key = keyState.selected;
    final hasAuthorization =
        key != null && key.provider == 'siliconflow' && key.isUsable;
    final controller = ref.read(imageGenerationControllerProvider.notifier);
    if (prompt.text.trim().isEmpty && !_promptError) {
      setState(() => _promptError = true);
    }
    final valid =
        form.currentState?.validate() ?? prompt.text.trim().isNotEmpty;
    if (!hasAuthorization) {
      controller.reportAuthorizationError();
      return;
    }
    if (!valid) {
      _selectionHint('请先填写画面描述');
      return;
    }
    FocusScope.of(context).unfocus();
    if (referencePath != null && maskPath != null) {
      controller.inpaint(
        referencePath!,
        maskPath!,
        prompt.text.trim(),
        key,
      );
    } else if (referencePath != null) {
      controller.imageToImage(referencePath!, prompt.text.trim(), key);
    } else {
      controller.generate(
        ImageGenerationInput(
          prompt: prompt.text,
          negativePrompt: negative.text,
          width: size,
          height: size,
          steps: steps.round(),
          guidance: guidance,
          count: count,
          seed: int.tryParse(seed.text.trim()),
        ),
        key,
      );
    }
  }

  String _imageFileName(String path) => path.split(RegExp(r'[\\/]')).last;

  Future<void> _shareImage(int index) async {
    final controller = ref.read(imageGenerationControllerProvider.notifier);
    await controller.save(index);
    if (!mounted) return;
    final images = ref.read(imageGenerationControllerProvider).images;
    final path = index < images.length ? images[index].savedPath : null;
    if (path == null) {
      setState(() => _saveNotice = '分享失败：图片尚未成功保存');
      return;
    }
    try {
      await ref
          .read(fileSharerProvider)
          .share(path, subject: _imageFileName(path));
    } catch (e) {
      if (mounted) setState(() => _saveNotice = '分享失败：$e');
    }
  }

  void _previewImage(int index) {
    final images = ref.read(imageGenerationControllerProvider).images;
    final bytes = index < images.length ? images[index].bytes : null;
    if (bytes == null) return;
    showDialog<void>(
      context: context,
      builder: (dialogContext) => Dialog(
        key: const Key('imageZoomDialog'),
        backgroundColor: Colors.black,
        insetPadding: EdgeInsets.zero,
        child: Stack(
          children: [
            Positioned.fill(
              child: InteractiveViewer(
                minScale: 0.5,
                maxScale: 5,
                child: Center(child: Image.memory(bytes, fit: BoxFit.contain)),
              ),
            ),
            Positioned(
              top: 8,
              right: 8,
              child: IconButton(
                tooltip: '关闭',
                icon: const Icon(Icons.close, color: Colors.white),
                onPressed: () => Navigator.of(dialogContext).pop(),
              ),
            ),
          ],
        ),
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
    final state = ref.watch(imageGenerationControllerProvider);
    final keyState = ref.watch(providerKeyControllerProvider);
    final key = keyState.selected;
    final authLoading = keyState.loading && keyState.items.isEmpty;
    final controller = ref.read(imageGenerationControllerProvider.notifier);
    final enabled = !state.busy && !picking;
    final hasAuthorization =
        key != null && key.provider == 'siliconflow' && key.isUsable;
    final showAuthorizationError =
        state.needsAuthorization || !hasAuthorization;
    final useMask = referencePath != null && maskPath != null;
    final generateLabel = useMask
        ? '执行局部重绘'
        : referencePath != null
        ? '用参考图生成'
        : '生成图片';
    ref.listen(imageGenerationControllerProvider.select((s) => s.error), (
      _,
      error,
    ) {
      if (error == null) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (error != ImageGenerationController.authorizationError) {
          ScaffoldMessenger.of(context)
            ..hideCurrentSnackBar()
            ..showSnackBar(SnackBar(content: Text(error)));
        }
        if (!scroll.hasClients) return;
        scroll.animateTo(
          0,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOut,
        );
      });
    });
    return ShellScaffold(
      title: '图片生成',
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 900),
          child: SingleChildScrollView(
            key: const Key('imageGenerationScroll'),
            controller: scroll,
            padding: EdgeInsets.fromLTRB(
              16,
              16,
              16,
              16 + MediaQuery.paddingOf(context).bottom,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                    Text(
                      'Kolors 文生图',
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                    Card(
                      key: const Key('imageAuthorizationSection'),
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'SiliconFlow 授权',
                              style: Theme.of(context).textTheme.titleSmall,
                            ),
                            const SizedBox(height: 4),
                            Text(
                              authLoading
                                  ? '正在读取 SiliconFlow 授权...'
                                  : showAuthorizationError
                                  ? '尚未绑定可用的 SiliconFlow 授权，图片生成暂不可用。'
                                  : '已选择 SiliconFlow 授权',
                            ),
                            if (keyState.error != null) ...[
                              const SizedBox(height: 8),
                              Text(
                                keyState.error!,
                                style: TextStyle(
                                  color: Theme.of(context).colorScheme.error,
                                ),
                              ),
                            ],
                            if (!authLoading && showAuthorizationError) ...[
                              const SizedBox(height: 8),
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      ImageGenerationController
                                          .authorizationError,
                                      key: const Key('imageAuthorizationError'),
                                      style: TextStyle(
                                        color: Theme.of(context)
                                            .colorScheme
                                            .error,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  OutlinedButton.icon(
                                    key: const Key('imageGoAuthorize'),
                                    onPressed: () => Navigator.of(context).push(
                                      MaterialPageRoute(
                                        builder: (_) =>
                                            const ProviderSettingsPage(),
                                      ),
                                    ),
                                    icon: const Icon(Icons.key_outlined),
                                    label: const Text('去授权'),
                                  ),
                                ],
                              ),
                            ] else if (!authLoading)
                              Align(
                                alignment: Alignment.centerLeft,
                                child: OutlinedButton.icon(
                                  key: const Key('imageManageProviders'),
                                  onPressed: () => Navigator.of(context).push(
                                    MaterialPageRoute(
                                      builder: (_) =>
                                          const ProviderSettingsPage(),
                                    ),
                                  ),
                                  icon: const Icon(Icons.settings_outlined),
                                  label: const Text('管理 Provider 授权'),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                    if (state.error != null && !state.needsAuthorization)
                      Text(
                        state.error!,
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.error,
                        ),
                      ),
                    Wrap(
                      spacing: 8,
                      children: [
                        for (final option in const [
                          ('avatar', '头像'),
                          ('landscape', '风景图'),
                          ('icon', '图标'),
                        ])
                          OutlinedButton(
                            key: Key('imageShortcut-${option.$1}'),
                            onPressed: enabled
                                ? () => _runShortcut(option.$1)
                                : null,
                            child: Text('生成${option.$2}'),
                          ),
                      ],
                    ),
                    if (referencePath == null)
                      OutlinedButton.icon(
                        onPressed: enabled
                            ? () => pickImage(mask: false)
                            : null,
                        icon: const Icon(Icons.image),
                        label: const Text('选择参考图'),
                      )
                    else
                      Card(
                        key: const Key('referenceImageCard'),
                        child: Padding(
                          padding: const EdgeInsets.all(12),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              ClipRRect(
                                borderRadius: BorderRadius.circular(8),
                                child: Image.file(
                                  File(referencePath!),
                                  key: const Key('referenceImageThumbnail'),
                                  width: 96,
                                  height: 96,
                                  cacheWidth: 192,
                                  fit: BoxFit.cover,
                                  errorBuilder: (_, __, ___) => Container(
                                    width: 96,
                                    height: 96,
                                    color: Theme.of(context)
                                        .colorScheme
                                        .surfaceContainerHighest,
                                    child: const Icon(Icons.image_outlined),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      '参考图',
                                      style: Theme.of(context)
                                          .textTheme
                                          .titleSmall,
                                    ),
                                    const SizedBox(height: 4),
                                    Text(
                                      '来自相册',
                                      key: const Key('referenceImageName'),
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                    const SizedBox(height: 4),
                                    Text(
                                      useMask ? '将结合蒙版执行局部重绘' : '将用这张图执行图生图',
                                      style: Theme.of(context)
                                          .textTheme
                                          .bodySmall,
                                    ),
                                  ],
                                ),
                              ),
                              Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  IconButton(
                                    key: const Key('removeReferenceImage'),
                                    tooltip: '移除参考图',
                                    onPressed: enabled
                                        ? () => setState(() {
                                            referencePath = null;
                                            maskPath = null;
                                          })
                                        : null,
                                    icon: const Icon(Icons.close),
                                  ),
                                  TextButton.icon(
                                    onPressed: enabled
                                        ? () => pickImage(mask: false)
                                        : null,
                                    icon: const Icon(
                                      Icons.swap_horiz,
                                      size: 18,
                                    ),
                                    label: const Text('更换'),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ),
                    if (referencePath != null)
                      OutlinedButton.icon(
                        onPressed: enabled ? () => pickImage(mask: true) : null,
                        icon: const Icon(Icons.brush),
                        label: Text(maskPath == null ? '选择蒙版' : '已选择蒙版'),
                      ),
                    Form(
                      key: form,
                      autovalidateMode: AutovalidateMode.onUserInteraction,
                      child: Column(
                        children: [
                          Semantics(
                            label: '画面描述',
                            hint: '输入要生成的画面描述',
                            textField: true,
                            child: TextFormField(
                              key: const Key('imagePrompt'),
                              controller: prompt,
                              focusNode: promptFocus,
                              enabled: enabled,
                              minLines: 2,
                              maxLines: 5,
                              decoration: const InputDecoration(
                                labelText: '画面描述',
                                hintText: '描述你想生成的画面',
                              ),
                              validator: (v) =>
                                  _promptError &&
                                      (v == null || v.trim().isEmpty)
                                  ? '请输入画面描述'
                                  : null,
                            ),
                          ),
                          const SizedBox(height: 12),
                          MergeSemantics(
                            child: Semantics(
                              label: '反向提示词',
                              textField: true,
                              child: TextFormField(
                                key: const Key('imageNegativePrompt'),
                                controller: negative,
                                enabled: enabled,
                                decoration: const InputDecoration(
                                  labelText: '反向提示词（可选）',
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(height: 12),
                          DropdownButtonFormField<int>(
                            key: const Key('imageSizeDropdown'),
                            initialValue: size,
                            decoration: const InputDecoration(
                              labelText: '选择尺寸',
                            ),
                            isExpanded: true,
                            items: [512, 768, 1024]
                                .map(
                                  (s) => DropdownMenuItem(
                                    value: s,
                                    child: Text(
                                      '$s × $s',
                                      key: Key('imageSize-$s'),
                                    ),
                                  ),
                                )
                                .toList(),
                            onChanged: enabled
                                ? (s) {
                                    setState(() => size = s!);
                                    _selectionHint('已选择尺寸 $s × $s');
                                  }
                                : null,
                          ),
                          const SizedBox(height: 12),
                          DropdownButtonFormField<int>(
                            key: const Key('imageCountDropdown'),
                            initialValue: count,
                            decoration: const InputDecoration(
                              labelText: '选择图片数量',
                            ),
                            isExpanded: true,
                            items: [1, 2, 3, 4]
                                .map(
                                  (n) => DropdownMenuItem(
                                    value: n,
                                    child: Text(
                                      '$n 张',
                                      key: Key('imageCount-$n'),
                                    ),
                                  ),
                                )
                                .toList(),
                            onChanged: enabled
                                ? (n) {
                                    setState(() => count = n!);
                                    _selectionHint('已选择生成 $n 张');
                                  }
                                : null,
                          ),
                          _sliderGroup(
                            icon: Icons.tune,
                            title: '推理步数',
                            valueLabel: '${steps.round()}',
                            range: '范围 20–49 · 推荐 49',
                            child: _accessibleSlider(
                              key: const Key('imageStepsSlider'),
                              label: '推理步数',
                              value: steps,
                              valueLabel: '${steps.round()}',
                              min: 20,
                              max: 49,
                              divisions: 29,
                              step: 1,
                              format: (value) => '${value.round()}',
                              onChanged: enabled
                                  ? (v) => setState(() => steps = v)
                                  : null,
                            ),
                          ),
                          const SizedBox(height: 12),
                          _sliderGroup(
                            icon: Icons.auto_fix_high,
                            title: '引导系数',
                            valueLabel: guidance.toStringAsFixed(1),
                            range: '范围 1–20 · 推荐 7.5',
                            child: _accessibleSlider(
                              key: const Key('imageGuidanceSlider'),
                              label: '引导系数',
                              value: guidance,
                              valueLabel: guidance.toStringAsFixed(1),
                              min: 1,
                              max: 20,
                              divisions: 38,
                              step: 0.5,
                              format: (value) => value.toStringAsFixed(1),
                              onChanged: enabled
                                  ? (v) => setState(() => guidance = v)
                                  : null,
                            ),
                          ),
                          MergeSemantics(
                            child: Semantics(
                              label: '随机种子',
                              hint: '留空自动生成，输入 0 到 2147483647 的整数',
                              textField: true,
                              child: TextFormField(
                                key: const Key('imageSeed'),
                                controller: seed,
                                enabled: enabled,
                                keyboardType: TextInputType.number,
                                textInputAction: TextInputAction.done,
                                autovalidateMode:
                                    AutovalidateMode.onUserInteraction,
                                inputFormatters: [
                                  FilteringTextInputFormatter.digitsOnly,
                                  LengthLimitingTextInputFormatter(10),
                                ],
                                decoration: const InputDecoration(
                                  labelText: '随机种子（留空自动生成）',
                                  hintText: '例如 42',
                                ),
                                validator: (v) =>
                                    v == null ||
                                        v.trim().isEmpty ||
                                        (int.tryParse(v) != null &&
                                            int.parse(v) >= 0 &&
                                            int.parse(v) <= 2147483647)
                                    ? null
                                    : '请输入 0 至 2147483647 的整数',
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),
                    if (state.cached) const Text('已读取缓存结果'),
                    Container(key: resultsKey),
                    for (var i = 0; i < state.images.length; i++)
                      Card(
                        child: Padding(
                          padding: const EdgeInsets.all(12),
                          child: Column(
                            children: [
                              Text('图片 ${i + 1}'),
                              if (state.images[i].bytes != null)
                                GestureDetector(
                                  onTap: () => _previewImage(i),
                                  child: Stack(
                                    children: [
                                      Image.memory(
                                        state.images[i].bytes!,
                                        height: 320,
                                        fit: BoxFit.contain,
                                        errorBuilder: (_, __, ___) =>
                                            const Text('图片格式无法预览'),
                                      ),
                                      Positioned(
                                        right: 6,
                                        top: 6,
                                        child: Material(
                                          color: Colors.black54,
                                          shape: const CircleBorder(),
                                          child: IconButton(
                                            key: Key('imageZoom-$i'),
                                            tooltip: '放大查看',
                                            visualDensity:
                                                VisualDensity.compact,
                                            icon: const Icon(
                                              Icons.zoom_in,
                                              color: Colors.white,
                                              size: 20,
                                            ),
                                            onPressed: () => _previewImage(i),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              if (state.images[i].error != null)
                                Text(state.images[i].error!),
                              if (state.images[i].error != null)
                                TextButton(
                                  onPressed: enabled
                                      ? () => controller.reload(i)
                                      : null,
                                  child: const Text('重新加载图片'),
                                ),
                              if (state.images[i].bytes != null)
                                Row(
                                  children: [
                                    Expanded(
                                      child: FilledButton.icon(
                                        key: Key('imageSave-$i'),
                                        onPressed: enabled
                                            ? () => _saveToDownloads(i)
                                            : null,
                                        icon: const Icon(
                                          Icons.download_rounded,
                                          size: 18,
                                        ),
                                        label: Text(
                                          state.saving == i
                                              ? '正在保存'
                                              : '保存图片',
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    IconButton.outlined(
                                      key: Key('imageShare-$i'),
                                      tooltip: '分享图片',
                                      onPressed: enabled
                                          ? () => _shareImage(i)
                                          : null,
                                      icon: const Icon(
                                        Icons.share_outlined,
                                        size: 18,
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    IconButton.outlined(
                                      key: Key('imageRegenerate-$i'),
                                      tooltip: '用当前参数重新生成',
                                      onPressed: enabled ? _submit : null,
                                      icon: const Icon(
                                        Icons.refresh,
                                        size: 18,
                                      ),
                                    ),
                                  ],
                                ),
                              if (state.images[i].savedPath != null)
                                SavedFileActions(
                                  path: state.images[i].savedPath!,
                                ),
                            ],
                          ),
                        ),
                      ),
                    if (_saveNotice != null)
                      Padding(
                        key: const Key('imageSaveNotice'),
                        padding: const EdgeInsets.only(top: 8),
                        child: Text(
                          _saveNotice!,
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ),
                    const SizedBox(height: 12),
                    if (state.busy) ...[
                      const LinearProgressIndicator(),
                      const SizedBox(height: 4),
                      const Text('正在生成或读取图片，请等待'),
                      const SizedBox(height: 8),
                    ],
                    if (referencePath != null)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Text(
                          useMask
                              ? '下方按钮将使用参考图和蒙版执行局部重绘。'
                              : '下方按钮将使用参考图执行图生图；尺寸、数量等参数仅用于文生图。',
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ),
                    if (state.images.isNotEmpty && !state.busy)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Text(
                          '已生成 ${state.images.length} 张，结果保留在下方，可继续微调参数。',
                          key: const Key('imageResultsHint'),
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ),
                    Opacity(
                      // 空态置灰与工作台「开始」一致：仍可点击，点击后给出
                      // 「请先填写画面描述」的明确提示。
                      opacity: prompt.text.trim().isEmpty && !state.busy
                          ? 0.5
                          : 1,
                      child: SizedBox(
                        width: double.infinity,
                        child: FilledButton.icon(
                          key: const Key('imageGenerate'),
                          onPressed: enabled ? _submit : null,
                          icon: Icon(
                            useMask
                                ? Icons.brush
                                : referencePath != null
                                ? Icons.image
                                : Icons.auto_awesome,
                          ),
                          label: Text(generateLabel),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
    );
  }
}
