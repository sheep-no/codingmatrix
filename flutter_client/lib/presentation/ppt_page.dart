// ignore_for_file: curly_braces_in_flow_control_structures
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../application/auth_controller.dart';
import '../application/background_tasks.dart';
import '../infrastructure/export/downloads_saver.dart';
import '../infrastructure/export/file_exporter.dart';
import '../infrastructure/ppt/ppt_client.dart';
import '../utils/server_time.dart';
import 'account_overlays.dart';
import 'saved_file_actions.dart';
import 'shell_scaffold.dart';

final pptClientProvider = Provider<PptClient>(
  (ref) => PptClient(
    ref.watch(authenticatedClientProvider),
    directoryProvider: ref.watch(pptStorageDirectoryProvider),
  ),
);

class PptPage extends ConsumerStatefulWidget {
  const PptPage({super.key});
  @override
  ConsumerState<PptPage> createState() => _PptPageState();
}

class _PptPageState extends ConsumerState<PptPage> {
  final topic = TextEditingController();
  final topicFocusNode = FocusNode();
  int generation = 0;
  bool busy = false;
  String? activeAction;
  String? taskId;
  String? pptId;
  String? savedPath;
  String? pdfPath;
  String? loadedTitle;
  int? loadedSlideCount;
  List<Map<String, dynamic>>? deckSlides;
  String message = '';
  bool messageIsError = false;
  String? topicError;
  bool topicEmpty = true;
  Future<void> Function()? _retryAction;

  @override
  void dispose() {
    generation++;
    topic.dispose();
    topicFocusNode.dispose();
    super.dispose();
  }

  void _resetAccount() {
    // Drop any in-flight generation so its late result cannot land in the
    // next account's state.
    generation++;
    _setBackgroundBusy(false);
    closeAccountOverlays(context);
    topic.clear();
    setState(() {
      busy = false;
      activeAction = null;
      taskId = null;
      pptId = null;
      savedPath = null;
      pdfPath = null;
      loadedTitle = null;
      loadedSlideCount = null;
      deckSlides = null;
      message = '';
      messageIsError = false;
      topicError = null;
      topicEmpty = true;
      _retryAction = null;
    });
  }

  void _setBackgroundBusy(bool busy) {
    final notifier = ref.read(pptGenerationBusyProvider.notifier);
    if (notifier.state != busy) notifier.state = busy;
  }

  void _onTopicChanged(String value) {
    final isEmpty = value.trim().isEmpty;
    if (topicError == null && isEmpty == topicEmpty) return;
    setState(() {
      topicEmpty = isEmpty;
      if (!isEmpty) topicError = null;
    });
  }

  /// A161: an empty topic used to return silently, so the buttons looked dead.
  /// Surface the inline required message and focus the field instead.
  bool _guardEmptyTopic() {
    if (topic.text.trim().isNotEmpty) {
      if (topicError != null) setState(() => topicError = null);
      return false;
    }
    setState(() => topicError = '请输入 PPT 主题与内容要求');
    topicFocusNode.requestFocus();
    return true;
  }

  void _announce(String text, {bool error = false}) {
    if (!mounted) return;
    setState(() {
      message = text;
      messageIsError = error;
      _retryAction = null;
    });
  }

  void _toast(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(text),
          duration: const Duration(seconds: 3),
          // A144：与图片保存的浮动提示保持一致，避免固定 SnackBar 贴底被
          // 系统手势区/页面底部内容遮挡而看不到。
          behavior: SnackBarBehavior.floating,
        ),
      );
  }

  Future<String?> _exportMobile(String path) async {
    final exporter = ref.read(fileExporterProvider);
    if (!exporter.isMobile) return null;
    return exporter.save(path);
  }

  Future<DownloadsSaveResult?> _saveDownloaded(
    String path,
    String format,
  ) async {
    final name = _downloadFileName(path);
    final saver = ref.read(downloadsSaverProvider);
    if (saver.isSupported) {
      final saved = await saver.save(
        path,
        fileName: name,
        mimeType: format == 'pdf' ? 'application/pdf' : 'application/vnd.openxmlformats-officedocument.presentationml.presentation',
      );
      if (saved != null) return saved;
    }
    final exported = await _exportMobile(path);
    if (exported == null) return null;
    return DownloadsSaveResult(
      path: exported,
      fileName: _downloadFileName(exported),
    );
  }

  String _downloadFileName(String path) => path.split(RegExp(r'[\\/]')).last;

  String _savedToast(DownloadsSaveResult saved) => saved.overwritten
      ? '已覆盖同名文件 Download/${saved.fileName}'
      : '已保存到 Download/${saved.fileName}';

  PptClient _client() => ref.read(pptClientProvider);

  static String _firstNonEmpty(List<Object?> values) {
    for (final value in values) {
      final text = value?.toString().trim() ?? '';
      if (text.isNotEmpty) return text;
    }
    return '';
  }

  static String _historyTime(Object? value) {
    final text = _firstNonEmpty([value]);
    if (text.isEmpty) return '时间未知';
    final parsed = parseServerTime(text);
    if (parsed == null) return text;
    String two(int number) => number.toString().padLeft(2, '0');
    return '${parsed.year}-${two(parsed.month)}-${two(parsed.day)} '
        '${two(parsed.hour)}:${two(parsed.minute)}';
  }

  static String _historySubtitle(Map<String, dynamic> item) {
    final count = int.tryParse(
      _firstNonEmpty([item['slide_count'], item['slides_count']]),
    );
    final rawStatus = _firstNonEmpty([item['status']]);
    const statuses = {
      'completed': '已完成',
      'failed': '失败',
      'processing': '生成中',
      'pending': '等待中',
    };
    return [
      _historyTime(item['created_at'] ?? item['create_time']),
      count == null ? '页数未知' : '$count 页',
      if (rawStatus.isNotEmpty) statuses[rawStatus] ?? rawStatus,
    ].join(' · ');
  }

  Future<void> generate({String? prompt}) async {
    final text = (prompt ?? topic.text).trim();
    if (busy) return;
    if (text.isEmpty) {
      _guardEmptyTopic();
      return;
    }
    final run = ++generation;
    final client = _client();
    setState(() {
      busy = true;
      _retryAction = null;
      taskId = null;
      pptId = null;
      loadedTitle = null;
      loadedSlideCount = null;
      deckSlides = null;
      message = '正在提交...';
      messageIsError = false;
    });
    try {
      final id = await client.generate(text);
      if (!mounted || run != generation) return;
      // 提交成功即清空输入并收起键盘，避免生成期间输入框仍显示上一轮主题。
      FocusScope.of(context).unfocus();
      topic.clear();
      await _trackTask(id, text, run);
    } catch (error) {
      if (mounted && run == generation) {
        setState(() {
          busy = false;
          message = '任务失败：$error';
          messageIsError = true;
          _retryAction = () => generate(prompt: text);
        });
      }
    } finally {
      if (mounted && run == generation) {
        FocusScope.of(context).unfocus();
        topic.clear();
      }
    }
  }

  /// 提交后持续轮询任务，直到拿到 `ppt_id` 或失败。
  ///
  /// 生成入口（直接生成 / 批准大纲生成）共用同一套状态流转，避免出现
  /// 「只显示任务号、没有进度卡和下载入口」的断链。
  Future<void> _trackTask(String id, String title, int run) async {
    setState(() {
      taskId = id;
      pptId = null;
      loadedTitle = title;
      loadedSlideCount = null;
      deckSlides = null;
      message = '任务已提交，正在生成...';
      messageIsError = false;
    });
    _setBackgroundBusy(true);
    try {
      final status = await _client().waitForCompletion(
        id,
        active: () => mounted && run == generation,
      );
      if (!mounted || run != generation) return;
      final result = status['result'];
      final output = result is Map ? result['ppt_id'] : null;
      if (output == null || output.toString().isEmpty) {
        throw StateError('任务完成但未返回 ppt_id');
      }
      final ppt = output.toString();
      final reported = result is Map ? result['slide_count'] : null;
      final deck = await _loadDeck(ppt);
      if (!mounted || run != generation) return;
      setState(() {
        pptId = ppt;
        deckSlides = deck;
        loadedSlideCount = reported is num
            ? reported.toInt()
            : (deck?.length ?? null);
        busy = false;
        message = '生成完成，可以下载';
        messageIsError = false;
      });
    } finally {
      if (run == generation) _setBackgroundBusy(false);
    }
  }

  Future<List<Map<String, dynamic>>?> _loadDeck(String ppt) async {
    try {
      final data = await _client().slides(ppt);
      final slides = data['slides'];
      if (slides is! List) return null;
      return [
        for (final slide in slides)
          if (slide is Map) Map<String, dynamic>.from(slide),
      ];
    } catch (_) {
      // Preview is a convenience; the deck itself already downloaded fine.
      return null;
    }
  }

  Future<void> _loadHistoryPreview(String ppt, int run) async {
    final deck = await _loadDeck(ppt);
    if (!mounted || run != generation || deck == null) return;
    setState(() {
      deckSlides = deck;
      loadedSlideCount ??= deck.length;
    });
  }

  Future<void> download() async {
    final id = pptId;
    if (id == null || busy) return;
    final run = generation;
    setState(() {
      busy = true;
      activeAction = 'pptx';
      message = '下载中...';
      messageIsError = false;
      _retryAction = null;
    });
    try {
      final path = await _client().download(id, (bytes) {
        if (mounted && run == generation) {
          setState(() => message = '下载中：$bytes bytes');
        }
      }, active: () => mounted && run == generation);
      if (!mounted || run != generation) return;
      DownloadsSaveResult? target;
      try {
        target = await _saveDownloaded(path, 'pptx');
      } catch (error) {
        if (!mounted || run != generation) return;
        setState(() {
          busy = false;
          activeAction = null;
          savedPath = path;
          message = 'PPTX 已下载，但导出失败：$error\n$path';
          messageIsError = true;
        });
        return;
      }
      if (!mounted || run != generation) return;
      final text = target == null
          ? 'PPTX 已下载到应用私有目录，可用下方“导出到...”保存到手机：$path'
          : 'PPTX 已保存到：${target.path}';
      setState(() {
        busy = false;
        activeAction = null;
        savedPath = path;
        message = text;
        messageIsError = false;
      });
      _toast(target == null ? '已保存到应用私有目录' : _savedToast(target));
    } catch (error) {
      if (!mounted || run != generation) return;
      final text = '下载失败：$error';
      setState(() {
        busy = false;
        activeAction = null;
        message = text;
        messageIsError = true;
      });
    }
  }

  Future<void> report() async {
    final id = taskId;
    if (id == null || busy) return;
    final run = generation;
    setState(() {
      busy = true;
      activeAction = 'report';
      message = '质量报告获取中...';
      messageIsError = false;
      _retryAction = null;
    });
    try {
      final value = await _client().qualityReport(id);
      if (!mounted || run != generation) return;
      setState(() {
        busy = false;
        activeAction = null;
        message = '质量报告已加载';
        messageIsError = false;
      });
      showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('质量报告'),
          content: SizedBox(
            width: double.maxFinite,
            child: SingleChildScrollView(
              child: _QualityReportView(report: value),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('关闭'),
            ),
          ],
        ),
      );
    } catch (error) {
      if (!mounted || run != generation) return;
      final text = '质量报告获取失败：$error';
      setState(() {
        busy = false;
        activeAction = null;
        message = text;
        messageIsError = true;
      });
    }
  }

  Future<void> history() async {
    if (busy) return;
    final run = generation;
    setState(() {
      busy = true;
      activeAction = 'history';
      message = '历史记录读取中...';
      messageIsError = false;
      _retryAction = null;
    });
    try {
      final items = await _client().history();
      if (!mounted || run != generation) return;
      setState(() {
        busy = false;
        activeAction = null;
        message = '历史记录已加载，选择一条继续操作';
      });
      showModalBottomSheet<void>(
        context: context,
        isDismissible: true,
        enableDrag: true,
        barrierLabel: '关闭历史记录',
        builder: (sheetContext) => ListView(
          children: [
            if (items.isEmpty)
              const ListTile(dense: true, title: Text('暂无历史记录')),
            for (final item in items)
              ListTile(
                title: Text(
                  _firstNonEmpty([item['title'], item['topic'], '未命名 PPT']),
                ),
                subtitle: Text(_historySubtitle(item)),
                trailing: const Icon(Icons.chevron_right),
                onTap: () {
                  final selectedPptId = _firstNonEmpty([
                    item['ppt_id'],
                    item['task_id'],
                    item['id'],
                  ]);
                  final selectedTaskId = _firstNonEmpty([
                    item['task_id'],
                    item['ppt_id'],
                    item['id'],
                  ]);
                  if (selectedPptId.isEmpty || selectedTaskId.isEmpty) {
                    _announce('这条历史缺少任务 ID，无法打开', error: true);
                    return;
                  }
                  final selectedTitle = _firstNonEmpty([
                    item['title'],
                    item['topic'],
                    '未命名 PPT',
                  ]);
                  final historySlideCount = int.tryParse(
                    _firstNonEmpty([item['slide_count'], item['slides_count']]),
                  );
                  Navigator.of(sheetContext).pop();
                  setState(() {
                    pptId = selectedPptId;
                    taskId = selectedTaskId;
                    savedPath = null;
                    pdfPath = null;
                    loadedTitle = selectedTitle;
                    // 历史列表已带成品总页数，先展示它；slides 接口返回后再以
                    // 实际页数校准，避免接口不可用时页数一直空着。
                    loadedSlideCount = historySlideCount;
                    deckSlides = null;
                    topic.text = selectedTitle;
                    // The inline "当前载入：…" label already tells the user what
                    // was loaded; setting a second persistent message here
                    // produced two duplicated load lines.
                    message = '';
                    messageIsError = false;
                  });
                  unawaited(_loadHistoryPreview(selectedPptId, run));
                },
              ),
          ],
        ),
      );
    } catch (e) {
      if (!mounted || run != generation) return;
      final text = '历史读取失败：$e';
      setState(() {
        busy = false;
        activeAction = null;
        message = text;
        messageIsError = true;
      });
    }
  }

  Future<void> downloadPdf() async {
    final id = pptId;
    if (id == null || busy) return;
    final run = generation;
    setState(() {
      busy = true;
      activeAction = 'pdf';
      message = 'PDF 下载中...';
      messageIsError = false;
      _retryAction = null;
    });
    try {
      final path = await _client().download(id, (_) {}, format: 'pdf');
      if (!mounted || run != generation) return;
      DownloadsSaveResult? target;
      try {
        target = await _saveDownloaded(path, 'pdf');
      } catch (error) {
        if (!mounted || run != generation) return;
        setState(() {
          busy = false;
          activeAction = null;
          pdfPath = path;
          message = 'PDF 已下载，但导出失败：$error\n$path';
          messageIsError = true;
        });
        return;
      }
      if (!mounted || run != generation) return;
      final text = target == null
          ? 'PDF 已下载到应用私有目录，可用下方“导出到...”保存到手机：$path'
          : 'PDF 已保存到：${target.path}';
      setState(() {
        busy = false;
        activeAction = null;
        pdfPath = path;
        message = text;
        messageIsError = false;
      });
      _toast(target == null ? '已保存到应用私有目录' : _savedToast(target));
    } catch (e) {
      if (!mounted || run != generation) return;
      final text = 'PDF 下载失败：$e';
      setState(() {
        busy = false;
        activeAction = null;
        message = text;
        messageIsError = true;
      });
    }
  }

  Future<void> _showPreview(List<Map<String, dynamic>> slides) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheetContext) => DraggableScrollableSheet(
        initialChildSize: 0.82,
        maxChildSize: 0.95,
        minChildSize: 0.4,
        expand: false,
        builder: (context, controller) => ListView.builder(
          key: const Key('pptPreviewSheet'),
          controller: controller,
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
          itemCount: slides.length,
          itemBuilder: (context, index) => Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: _PreviewSlideCard(index: index, slide: slides[index]),
          ),
        ),
      ),
    );
  }

  Future<void> createOutline({String? prompt}) async {
    final text = (prompt ?? topic.text).trim();
    if (busy) return;
    if (text.isEmpty) {
      _guardEmptyTopic();
      return;
    }
    final run = generation;
    setState(() {
      busy = true;
      _retryAction = null;
    });
    try {
      final result = await _client().createOutline(text);
      if (!mounted || run != generation) return;
      final id = '${result['outline_id'] ?? result['id'] ?? ''}';
      // The topic field still owns focus while the outline dialog opens, so the
      // soft keyboard covers the lower half of the dialog and the approve
      // button. Drop focus before presenting it.
      FocusManager.instance.primaryFocus?.unfocus();
      SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
      final submittedTaskId = await showDialog<String>(
        context: context,
        // Let the dialog shrink above the IME on devices that re-show it.
        useSafeArea: true,
        builder: (dialogContext) {
          var submitting = false;
          var saving = false;
          var current = Map<String, dynamic>.from(result);
          final slides = current['slides'] is List
              ? current['slides'] as List
              : const <dynamic>[];
          var pageCount =
              int.tryParse('${current['slide_limit'] ?? ''}') ??
              (slides.isEmpty ? 1 : slides.length + 1);
          var templateId = '${current['template_id'] ?? 'modern'}';
          var scenario = '${current['scenario'] ?? 'general'}';
          var dirty = false;
          String? editError;
          const templateLabels = <String, String>{
            'modern': '现代简约',
            'business_report': '商务汇报',
            'pitch_deck': '产品路演',
            'academic': '学术论文',
            'minimal': '简约风格',
            'tech': '科技蓝调',
            'education': '教育培训',
            'elegant': '优雅商务',
            'medical': '医疗健康',
          };
          const scenarioLabels = <String, String>{
            'general': '通用',
            'business': '商业',
            'data_report': '数据报告',
            'product_pitch': '产品路演',
            'academic': '学术',
            'education': '教育',
          };
          return StatefulBuilder(
            builder: (context, setDialogState) => AlertDialog(
              title: const Text('PPT 大纲'),
              content: SizedBox(
                width: 520,
                height: MediaQuery.sizeOf(context).height * 0.62,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (submitting || saving) ...[
                      const LinearProgressIndicator(),
                      const SizedBox(height: 8),
                      Text(
                        submitting ? '正在提交并开始生成...' : '正在保存大纲调整...',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                      const SizedBox(height: 8),
                    ],
                    _OutlineEditBar(
                      pageCount: pageCount,
                      templateId: templateId,
                      templateLabels: templateLabels,
                      scenario: scenario,
                      scenarioLabels: scenarioLabels,
                      enabled: !submitting && !saving,
                      onPageCount: (value) {
                        if (value == null || value == pageCount) return;
                        setDialogState(() {
                          pageCount = value;
                          dirty = true;
                          editError = null;
                        });
                      },
                      onTemplate: (value) {
                        if (value == null || value == templateId) return;
                        setDialogState(() {
                          templateId = value;
                          dirty = true;
                          editError = null;
                        });
                      },
                      onScenario: (value) {
                        if (value == null || value == scenario) return;
                        setDialogState(() {
                          scenario = value;
                          dirty = true;
                          editError = null;
                        });
                      },
                    ),
                    if (editError != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: Text(
                          editError!,
                          style: TextStyle(
                            color: Theme.of(context).colorScheme.error,
                          ),
                        ),
                      ),
                    const SizedBox(height: 8),
                    Expanded(
                      child: Focus(
                        canRequestFocus: false,
                        skipTraversal: true,
                        child: _OutlinePreview(outline: current),
                      ),
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: submitting || saving
                      ? null
                      : () => Navigator.pop(dialogContext),
                  child: const Text('关闭'),
                ),
                if (id.isNotEmpty)
                  OutlinedButton(
                    key: const Key('pptOutlineSave'),
                    onPressed: submitting || saving
                        ? null
                        : () async {
                            setDialogState(() {
                              saving = true;
                              editError = null;
                            });
                            try {
                              final updated = await _client().updateOutline(
                                id,
                                numSlides: pageCount,
                                templateId: templateId,
                                scenario: scenario,
                              );
                              if (!dialogContext.mounted) return;
                              setDialogState(() {
                                current = updated;
                                dirty = false;
                                saving = false;
                              });
                            } catch (error) {
                              if (!dialogContext.mounted) return;
                              setDialogState(() {
                                saving = false;
                                editError = '保存失败：$error';
                              });
                            }
                          },
                    child: const Text('保存调整'),
                  ),
                if (id.isNotEmpty)
                  FilledButton(
                    onPressed: submitting || saving
                        ? null
                        : () async {
                            setDialogState(() => submitting = true);
                            final client = _client();
                            try {
                              if (dirty) {
                                await client.updateOutline(
                                  id,
                                  numSlides: pageCount,
                                  templateId: templateId,
                                  scenario: scenario,
                                );
                              }
                              await client.approveOutline(id);
                              final generated = await client
                                  .generateFromOutline(id);
                              final taskId =
                                  '${generated['task_id'] ?? generated['id'] ?? ''}';
                              if (dialogContext.mounted)
                                Navigator.pop(dialogContext, taskId);
                            } catch (e) {
                              if (mounted && run == generation)
                                _announce('生成提交失败：$e', error: true);
                              if (dialogContext.mounted)
                                Navigator.pop(dialogContext);
                            }
                          },
                    child: const Text('批准并生成'),
                  ),
              ],
            ),
          );
        },
      );
      if (!mounted || run != generation) return;
      if (submittedTaskId != null && submittedTaskId.isNotEmpty) {
        try {
          await _trackTask(submittedTaskId, text, run);
        } catch (error) {
          if (mounted && run == generation) {
            setState(() {
              busy = false;
              message = '生成失败：$error';
              messageIsError = true;
              _retryAction = () => createOutline(prompt: text);
            });
          }
        }
      }
    } catch (e) {
      if (mounted && run == generation) {
        setState(() {
          message = '大纲创建失败：$e';
          messageIsError = true;
          _retryAction = () => createOutline(prompt: text);
        });
      }
    } finally {
      if (mounted && run == generation) {
        FocusScope.of(context).unfocus();
        topic.clear();
        setState(() => busy = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(
      authControllerProvider.select((s) => s.session?.accessTokenRef),
      (_, __) => _resetAccount(),
    );
    ref.listen(apiBaseUrlProvider, (_, __) => _resetAccount());
    return ShellScaffold(
      title: 'PPT 生成',
      actions: [
        IconButton(
          onPressed: busy ? null : history,
          icon: const Icon(Icons.history),
        ),
      ],
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              controller: topic,
              focusNode: topicFocusNode,
              // A five-line box left a large blank block above the actions on
              // tall screens. Three lines are enough to see a full request and
              // still grow while typing.
              minLines: 3,
              maxLines: 6,
              onChanged: _onTopicChanged,
              decoration: InputDecoration(
                labelText: 'PPT 主题与内容要求',
                errorText: topicError,
              ),
            ),
            if (loadedTitle != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '当前载入：$loadedTitle',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                    if (loadedSlideCount != null && loadedSlideCount! > 0)
                      _InfoChip(label: '共 $loadedSlideCount 页'),
                  ],
                ),
              ),
            const SizedBox(height: 16),
            Row(
              children: [
                Expanded(
                  child: Opacity(
                    // A161: match the workbench start button, which greys out
                    // while empty but stays tappable so the tap surfaces the
                    // required hint.
                    opacity: topicEmpty && !busy ? 0.5 : 1,
                    child: FilledButton(
                      onPressed: busy ? null : generate,
                      child: Text(busy ? '处理中...' : '生成 PPT'),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Opacity(
                    opacity: topicEmpty && !busy ? 0.5 : 1,
                    child: OutlinedButton(
                      onPressed: busy ? null : createOutline,
                      child: const Text('先生成 PPT 大纲'),
                    ),
                  ),
                ),
              ],
            ),
            if (taskId != null && pptId == null)
              Container(
                margin: const EdgeInsets.only(top: 12),
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Row(
                  children: [
                    const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '正在生成 PPT，请稍候…',
                            style: Theme.of(context).textTheme.bodyMedium,
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '任务编号：$taskId',
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            if (pptId != null)
              Row(
                children: [
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: busy ? null : download,
                      icon: const Icon(Icons.download),
                      label: Text(
                        activeAction == 'pptx' ? 'PPTX 下载中...' : '下载 PPTX',
                      ),
                    ),
                  ),
                  if (deckSlides != null && deckSlides!.isNotEmpty) ...[
                    const SizedBox(width: 8),
                    IconButton.outlined(
                      key: const Key('pptPreviewButton'),
                      tooltip: '预览幻灯片',
                      onPressed: busy ? null : () => _showPreview(deckSlides!),
                      icon: const Icon(Icons.slideshow_outlined),
                    ),
                  ],
                  const SizedBox(width: 8),
                  // Secondary outputs stay one tap away without pushing the
                  // primary download below the fold on phone screens.
                  PopupMenuButton<String>(
                    key: const Key('pptMoreActions'),
                    tooltip: '更多操作',
                    enabled: !busy,
                    onSelected: (value) {
                      if (value == 'report') {
                        report();
                      } else if (value == 'pdf') {
                        downloadPdf();
                      }
                    },
                    itemBuilder: (context) => const [
                      PopupMenuItem(value: 'report', child: Text('查看质量报告')),
                      PopupMenuItem(value: 'pdf', child: Text('下载 PDF')),
                    ],
                    child: const Padding(
                      padding: EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 14,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [Text('更多'), Icon(Icons.arrow_drop_down)],
                      ),
                    ),
                  ),
                ],
              ),
            if (pptId != null &&
                (activeAction == 'report' || activeAction == 'pdf'))
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Row(
                  children: [
                    const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      activeAction == 'report' ? '质量报告获取中...' : 'PDF 下载中...',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ],
                ),
              ),
            if (message.isNotEmpty)
              Container(
                margin: const EdgeInsets.only(top: 12, bottom: 4),
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                decoration: BoxDecoration(
                  color: messageIsError
                      ? Theme.of(context).colorScheme.errorContainer
                      : Theme.of(context).colorScheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      messageIsError ? Icons.error_outline : Icons.info_outline,
                      size: 18,
                    ),
                    const SizedBox(width: 8),
                    Expanded(child: SelectableText(message)),
                    if (messageIsError && _retryAction != null)
                      TextButton(
                        onPressed: busy ? null : () => _retryAction!(),
                        child: const Text('重试'),
                      ),
                  ],
                ),
              ),
            if (savedPath != null) SavedFileActions(path: savedPath!),
            if (pdfPath != null) SavedFileActions(path: pdfPath!),
          ],
        ),
      ),
    );
  }
}

class _QualityReportView extends StatelessWidget {
  const _QualityReportView({required this.report});

  final Map<String, dynamic> report;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final score = _number(report['overall_score']) ?? 0;
    final status = _text(report['status']);
    final mode = _text(report['quality_mode']);
    final version = _text(report['outline_version']);
    final degraded = _text(report['degraded_stage']);
    final issues = (report['issues'] is List ? report['issues'] as List : [])
        .whereType<Map>()
        .map((item) => Map<String, dynamic>.from(item))
        .toList();
    final rawScores = report['slide_scores'];
    final scores = <String, double>{};
    if (rawScores is Map) {
      for (final entry in rawScores.entries) {
        final value = _number(entry.value);
        if (value != null) scores['${entry.key}'] = value;
      }
    }
    final scoreEntries = scores.entries.toList()
      ..sort((a, b) => _slideOrder(a.key).compareTo(_slideOrder(b.key)));
    final rawReflow = report['reflow_attempts'];
    final reflows = <String, int>{};
    if (rawReflow is Map) {
      for (final entry in rawReflow.entries) {
        final value = _number(entry.value)?.round();
        if (value != null) reflows['${entry.key}'] = value;
      }
    }
    final manual =
        (report['manual_review_slides'] is List
                ? report['manual_review_slides'] as List
                : [])
            .map((item) => _text(item))
            .where((item) => item.isNotEmpty)
            .toList();
    final slideCount = _number(report['slide_count'])?.toInt();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: colors.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Row(
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    score.toStringAsFixed(
                      score == score.roundToDouble() ? 0 : 1,
                    ),
                    style: Theme.of(context).textTheme.displaySmall?.copyWith(
                      color: _scoreColor(score, colors),
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  Text('总体评分', style: Theme.of(context).textTheme.labelMedium),
                ],
              ),
              const SizedBox(width: 20),
              Expanded(
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    if (status.isNotEmpty)
                      _InfoChip(label: _statusLabel(status)),
                    if (mode.isNotEmpty) _InfoChip(label: _modeLabel(mode)),
                    if (version.isNotEmpty) _InfoChip(label: '大纲版本 $version'),
                    if (slideCount != null && slideCount > 0)
                      _InfoChip(label: '共 $slideCount 页'),
                    // 无问题时不再重复「0 项问题」，下方「问题 无」已表达。
                    if (issues.isNotEmpty)
                      _InfoChip(label: '${issues.length} 项问题'),
                  ],
                ),
              ),
            ],
          ),
        ),
        if (degraded.isNotEmpty) ...[
          const SizedBox(height: 12),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: colors.errorContainer,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Text(
              '质量检查已降级：${_degradedLabel(degraded)}',
              style: TextStyle(color: colors.onErrorContainer),
            ),
          ),
        ],
        const SizedBox(height: 20),
        _QualitySectionTitle(
          title: '问题',
          trailing: issues.isEmpty ? '无' : '${issues.length} 项',
        ),
        const SizedBox(height: 8),
        if (issues.isEmpty)
          Row(
            children: [
              Icon(Icons.check_circle_outline, size: 18, color: colors.primary),
              const SizedBox(width: 8),
              const Text('未发现质量问题'),
            ],
          )
        else
          for (final issue in issues) _QualityIssueCard(issue: issue),
        if (scoreEntries.isNotEmpty) ...[
          const SizedBox(height: 20),
          const _QualitySectionTitle(title: '分页评分'),
          const SizedBox(height: 8),
          for (final entry in scoreEntries)
            _SlideScoreRow(label: _slideLabel(entry.key), score: entry.value),
        ],
        if (reflows.isNotEmpty) ...[
          const SizedBox(height: 20),
          const _QualitySectionTitle(title: '自动重排'),
          const SizedBox(height: 8),
          for (final entry in reflows.entries)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Text('${_slideLabel(entry.key)}：${entry.value} 次'),
            ),
        ],
        if (manual.isNotEmpty) ...[
          const SizedBox(height: 20),
          const _QualitySectionTitle(title: '需人工复核'),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final slide in manual) _InfoChip(label: _slideLabel(slide)),
            ],
          ),
        ],
      ],
    );
  }

  static double? _number(Object? value) {
    if (value is num) return value.toDouble();
    return double.tryParse('${value ?? ''}'.trim());
  }

  static int _slideOrder(String id) {
    if (id == '__cover__') return 0;
    final match = RegExp(r'(\d+)').firstMatch(id);
    return match == null ? 9999 : int.tryParse(match.group(1)!) ?? 9999;
  }

  static String _slideLabel(String id) {
    if (id == '__cover__') return '封面';
    final match = RegExp(r'^slide-(\d+)$').firstMatch(id);
    return match == null ? id : '第 ${match.group(1)} 页';
  }

  static String _statusLabel(String value) =>
      const {
        'completed': '已完成',
        'failed': '失败',
        'processing': '生成中',
        'pending': '等待中',
      }[value] ??
      value;

  static String _modeLabel(String value) =>
      const {'standard': '标准质量', 'refined': '精修质量'}[value] ?? value;

  static String _degradedLabel(String value) =>
      const {'vision_review_unavailable': '视觉审查不可用'}[value] ?? value;

  static Color _scoreColor(double score, ColorScheme colors) {
    if (score >= 85) return colors.primary;
    if (score >= 60) return colors.tertiary;
    return colors.error;
  }
}

class _QualitySectionTitle extends StatelessWidget {
  const _QualitySectionTitle({required this.title, this.trailing});

  final String title;
  final String? trailing;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Expanded(
          child: Text(title, style: Theme.of(context).textTheme.titleSmall),
        ),
        if (trailing != null)
          Text(trailing!, style: Theme.of(context).textTheme.labelMedium),
      ],
    );
  }
}

class _QualityIssueCard extends StatelessWidget {
  const _QualityIssueCard({required this.issue});

  final Map<String, dynamic> issue;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final severity = _text(issue['severity']);
    final type = _text(issue['issue_type']);
    final slide = _text(issue['slide_id']);
    final message = _text(issue['message']);
    final fix = _text(issue['fix_action']);
    final confidence = _text(issue['confidence']);
    final severityColor = switch (severity) {
      'high' => colors.error,
      'medium' => colors.tertiary,
      _ => colors.primary,
    };
    final isHigh = severity == 'high';
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        border: Border.all(color: severityColor.withValues(alpha: 0.35)),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _SeverityBadge(
                label: _severityLabel(severity),
                color: severityColor,
                emphasized: isHigh,
              ),
              _InfoChip(label: _issueTypeLabel(type)),
              if (slide.isNotEmpty) _InfoChip(label: _slideLabel(slide)),
            ],
          ),
          if (message.isNotEmpty) ...[const SizedBox(height: 8), Text(message)],
          if (fix.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              '处理建议：${_fixLabel(fix)}',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
          if (confidence.isNotEmpty &&
              confidence != '0' &&
              confidence != '0.0') ...[
            const SizedBox(height: 6),
            Text(
              '置信度：${_confidenceLabel(confidence)}',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ],
      ),
    );
  }

  static String _slideLabel(String id) => _QualityReportView._slideLabel(id);

  static String _severityLabel(String value) =>
      const {'high': '高优先级', 'medium': '中优先级', 'low': '低优先级'}[value] ?? value;

  static String _issueTypeLabel(String value) =>
      const {
        'text_overflow': '文本溢出',
        'content_density': '内容过密',
        'unsafe_margin': '超出安全区',
        'low_contrast': '对比度不足',
        'font_size_floor': '字号过小',
        'image_distortion': '图片变形',
        'element_overlap': '元素重叠',
        'layout_repetition': '布局重复',
        'vision_review_unavailable': '视觉审查不可用',
      }[value] ??
      value;

  static String _fixLabel(String value) =>
      const {
        'reduce_content_blocks': '精简页面内容',
        'reduce_text_or_switch_layout': '缩短文本或切换版式',
        'move_into_safe_area': '移回安全区域',
        'adjust_text_color': '调整文字颜色',
        'raise_font_size': '增大字号',
        'preserve_aspect_ratio': '保持图片比例',
        'reposition_elements': '重新排列元素',
        'switch_layout': '切换版式',
      }[value] ??
      value;

  static String _confidenceLabel(String value) {
    final parsed = double.tryParse(value);
    if (parsed == null) return value;
    final percent = parsed <= 1 ? parsed * 100 : parsed;
    return '${percent.round()}%';
  }
}

/// Severity used to render as an ordinary grey chip, so a high-priority issue
/// looked the same as metadata. Fill the badge for high severity.
class _SeverityBadge extends StatelessWidget {
  const _SeverityBadge({
    required this.label,
    required this.color,
    required this.emphasized,
  });

  final String label;
  final Color color;
  final bool emphasized;

  @override
  Widget build(BuildContext context) {
    final foreground = emphasized ? Colors.white : color;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: emphasized ? color : color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.6)),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        child: Text(
          label,
          style: Theme.of(context).textTheme.labelSmall?.copyWith(
            color: foreground,
            fontWeight: emphasized ? FontWeight.w700 : FontWeight.w500,
          ),
        ),
      ),
    );
  }
}

/// Renders one deck page in the post-generation preview. Slides arrive from the
/// `/slides` endpoint with a synthetic cover entry first.
class _PreviewSlideCard extends StatelessWidget {
  const _PreviewSlideCard({required this.index, required this.slide});

  final int index;
  final Map<String, dynamic> slide;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isCover =
        slide['is_cover'] == true ||
        _text(slide['slide_type']) == 'cover' ||
        _text(slide['type']) == 'cover';
    final title = _text(slide['title']);
    final keyMessage = _text(slide['key_message']);
    final blocks = slide['content_blocks'] is List
        ? slide['content_blocks'] as List
        : (slide['blocks'] is List ? slide['blocks'] as List : const []);
    return Container(
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: theme.colorScheme.outlineVariant),
      ),
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              CircleAvatar(
                radius: 12,
                child: Text(
                  '${index + 1}',
                  style: const TextStyle(fontSize: 12),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title.isEmpty ? '第 ${index + 1} 页' : title,
                  style: theme.textTheme.titleSmall,
                ),
              ),
              if (isCover) _InfoChip(label: '封面'),
            ],
          ),
          if (keyMessage.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(keyMessage),
          ],
          for (final block in blocks)
            if (block is Map)
              if (_text(block['content']).isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('• '),
                      Expanded(child: Text(_text(block['content']))),
                    ],
                  ),
                ),
        ],
      ),
    );
  }
}

class _SlideScoreRow extends StatelessWidget {
  const _SlideScoreRow({required this.label, required this.score});

  final String label;
  final double score;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final normalized = (score / 100).clamp(0.0, 1.0);
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Row(
        children: [
          SizedBox(width: 72, child: Text(label)),
          Expanded(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: normalized,
                minHeight: 6,
                color: _QualityReportView._scoreColor(score, colors),
                backgroundColor: colors.surfaceContainerHighest,
              ),
            ),
          ),
          const SizedBox(width: 12),
          SizedBox(
            width: 42,
            child: Text(
              score.toStringAsFixed(score == score.roundToDouble() ? 0 : 1),
              textAlign: TextAlign.right,
            ),
          ),
        ],
      ),
    );
  }
}

class _OutlineEditBar extends StatelessWidget {
  const _OutlineEditBar({
    required this.pageCount,
    required this.templateId,
    required this.templateLabels,
    required this.scenario,
    required this.scenarioLabels,
    required this.enabled,
    required this.onPageCount,
    required this.onTemplate,
    required this.onScenario,
  });

  final int pageCount;
  final String templateId;
  final Map<String, String> templateLabels;
  final String scenario;
  final Map<String, String> scenarioLabels;
  final bool enabled;
  final ValueChanged<int?> onPageCount;
  final ValueChanged<String?> onTemplate;
  final ValueChanged<String?> onScenario;

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        InputDecorator(
          decoration: const InputDecoration(
            labelText: '页数',
            isDense: true,
            border: OutlineInputBorder(),
          ),
          child: DropdownButtonHideUnderline(
            child: DropdownButton<int>(
              key: const Key('outlinePageCount'),
              value: pageCount.clamp(1, 30),
              isDense: true,
              onChanged: enabled ? onPageCount : null,
              items: [
                for (var value = 1; value <= 30; value++)
                  DropdownMenuItem(value: value, child: Text('$value 页')),
              ],
            ),
          ),
        ),
        InputDecorator(
          decoration: const InputDecoration(
            labelText: '模板',
            isDense: true,
            border: OutlineInputBorder(),
          ),
          child: DropdownButtonHideUnderline(
            child: DropdownButton<String>(
              key: const Key('outlineTemplate'),
              value: templateLabels.containsKey(templateId)
                  ? templateId
                  : 'modern',
              isDense: true,
              onChanged: enabled ? onTemplate : null,
              items: [
                for (final entry in templateLabels.entries)
                  DropdownMenuItem(value: entry.key, child: Text(entry.value)),
              ],
            ),
          ),
        ),
        InputDecorator(
          decoration: const InputDecoration(
            labelText: '风格',
            isDense: true,
            border: OutlineInputBorder(),
          ),
          child: DropdownButtonHideUnderline(
            child: DropdownButton<String>(
              key: const Key('outlineScenario'),
              value: scenarioLabels.containsKey(scenario)
                  ? scenario
                  : 'general',
              isDense: true,
              onChanged: enabled ? onScenario : null,
              items: [
                for (final entry in scenarioLabels.entries)
                  DropdownMenuItem(value: entry.key, child: Text(entry.value)),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _OutlinePreview extends StatelessWidget {
  const _OutlinePreview({required this.outline});

  final Map<String, dynamic> outline;

  @override
  Widget build(BuildContext context) {
    final rawSlides = outline['slides'];
    final slides = rawSlides is List ? rawSlides : const <dynamic>[];
    final title = _text(outline['title']);
    final totalPages =
        int.tryParse(_text(outline['slide_limit'])) ?? (slides.length + 1);
    final chips = <Widget>[
      _InfoChip(label: '$totalPages 页'),
      if (_text(outline['scenario']).isNotEmpty)
        _InfoChip(label: _scenarioLabel(_text(outline['scenario']))),
      if (_text(outline['template_id']).isNotEmpty)
        _InfoChip(label: '模板 ${_text(outline['template_id'])}'),
      if (_text(outline['status']).isNotEmpty)
        _InfoChip(label: _statusLabel(_text(outline['status']))),
    ];

    return ListView(
      children: [
        if (title.isNotEmpty) ...[
          Text(title, style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
        ],
        Wrap(spacing: 8, runSpacing: 8, children: chips),
        const SizedBox(height: 16),
        if (slides.isEmpty)
          const Text('大纲未返回幻灯片内容')
        else
          for (var index = 0; index < slides.length; index++)
            _OutlineSlideCard(index: index, slide: slides[index]),
      ],
    );
  }

  static String _scenarioLabel(String value) {
    const labels = {
      'business': '商业',
      'data_report': '数据报告',
      'product_pitch': '产品路演',
      'academic': '学术',
      'education': '教育',
      'general': '通用',
    };
    return labels[value] ?? value;
  }

  static String _statusLabel(String value) {
    const labels = {'draft': '草稿', 'approved': '已批准'};
    return labels[value] ?? value;
  }
}

class _OutlineSlideCard extends StatelessWidget {
  const _OutlineSlideCard({required this.index, required this.slide});

  final int index;
  final dynamic slide;

  @override
  Widget build(BuildContext context) {
    if (slide is! Map) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Text('${index + 1}. ${_text(slide)}'),
      );
    }

    final data = Map<String, dynamic>.from(slide as Map);
    final title = _text(data['title']);
    final keyMessage = _text(data['key_message']);
    final slideType = _text(data['slide_type']);
    final blocks = data['content_blocks'] is List
        ? data['content_blocks'] as List
        : const <dynamic>[];
    final asset = data['asset_intent'];
    final assetDescription = asset is Map ? _text(asset['description']) : '';
    final notes = _text(data['speaker_notes']);

    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                CircleAvatar(
                  radius: 12,
                  child: Text(
                    '${index + 1}',
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    title.isEmpty ? '第 ${index + 1} 页' : title,
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                ),
                if (slideType.isNotEmpty) const SizedBox(width: 8),
                if (slideType.isNotEmpty)
                  _InfoChip(label: _slideTypeLabel(slideType)),
              ],
            ),
            if (keyMessage.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(keyMessage),
            ],
            for (final block in blocks)
              if (block is Map && _text(block['content']).isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('• '),
                      Expanded(child: Text(_text(block['content']))),
                    ],
                  ),
                ),
            if (assetDescription.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(
                '配图：$assetDescription',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
            if (notes.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(
                '演讲备注：$notes',
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ],
        ),
      ),
    );
  }

  static String _slideTypeLabel(String value) =>
      const {
        'cover': '封面',
        'agenda': '目录',
        'section': '章节',
        'key_points': '要点',
        'image_text': '图文',
        'data': '数据',
        'comparison': '对比',
        'timeline': '时间线',
        'process': '流程',
        'summary': '总结',
        'closing': '结束',
      }[value] ??
      value;
}

class _InfoChip extends StatelessWidget {
  const _InfoChip({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 140),
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.labelSmall,
          ),
        ),
      ),
    );
  }
}

String _text(dynamic value) => value == null ? '' : value.toString().trim();
