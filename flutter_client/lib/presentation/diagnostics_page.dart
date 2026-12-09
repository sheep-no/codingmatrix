import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../application/auth_controller.dart';
import '../utils/server_time.dart';
import 'shell_scaffold.dart';

/// Read-only snapshot of every time source the app touches.
///
/// A132 was reported as "time off by 12 hours", but the emulator clock itself
/// jumps, so the honest diagnostic is to show each source side by side: device
/// timezone, device clock, server clock, and the raw ISO strings the API
/// returned. Whoever reports a wrong time can then point at the source.
class DiagnosticsPage extends ConsumerStatefulWidget {
  const DiagnosticsPage({super.key});

  @override
  ConsumerState<DiagnosticsPage> createState() => _DiagnosticsPageState();
}

class _DiagnosticsPageState extends ConsumerState<DiagnosticsPage> {
  bool _loading = false;
  String? _error;
  String? _serverRaw;
  String? _sessionRaw;
  String? _sessionRequirement;
  DateTime? _fetchedAt;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final baseUrl = ref.read(apiBaseUrlProvider);
      final health = await ref
          .read(httpClientProvider)
          .get(Uri.parse(baseUrl).resolve('/api/v1/health'))
          .timeout(const Duration(seconds: 10));
      final healthJson = jsonDecode(health.body) as Map<String, dynamic>;
      String? sessionRaw;
      String? sessionRequirement;
      try {
        final sessions =
            await ref.read(authenticatedClientProvider).requestJson(
                  '/api/v1/agent/sessions',
                )
                as Map;
        final list = sessions['sessions'] as List? ?? const [];
        if (list.isNotEmpty) {
          final latest = Map<String, dynamic>.from(list.first as Map);
          sessionRaw = latest['updated_at']?.toString();
          sessionRequirement = latest['requirement']?.toString();
        }
      } catch (_) {
        // Session list is optional; the health timestamp already proves the
        // server clock. A missing list must not hide the rest.
      }
      if (!mounted) return;
      setState(() {
        _serverRaw = healthJson['timestamp']?.toString();
        _sessionRaw = sessionRaw;
        _sessionRequirement = sessionRequirement;
        _fetchedAt = DateTime.now();
        _loading = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = '$error';
        _loading = false;
      });
    }
  }

  String get _report {
    final now = DateTime.now();
    final serverLocal = parseServerTime(_serverRaw);
    final sessionLocal = parseServerTime(_sessionRaw);
    return [
      '设备时区: ${now.timeZoneName} (${_formatOffset(now.timeZoneOffset)})',
      '设备当前时间: ${_formatDateTime(now)}',
      '服务端原始时间戳: ${_serverRaw ?? '未获取'}',
      '服务端解析后: ${serverLocal == null ? '未获取' : _formatDateTime(serverLocal)}',
      '最近会话: ${_sessionRequirement ?? '无'}',
      '最近会话 updated_at 原始值: ${_sessionRaw ?? '无'}',
      '最近会话解析后: ${sessionLocal == null ? '无' : _formatDateTime(sessionLocal)}',
      '抓取时刻: ${_fetchedAt == null ? '未获取' : _formatDateTime(_fetchedAt!)}',
    ].join('\n');
  }

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: _report));
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('诊断信息已复制')));
  }

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    final serverLocal = parseServerTime(_serverRaw);
    final sessionLocal = parseServerTime(_sessionRaw);
    return ShellScaffold(
      title: '系统诊断',
      actions: [
        OutlinedButton.icon(
          onPressed: _loading ? null : _load,
          icon: const Icon(Icons.refresh),
          label: const Text('刷新'),
        ),
        const SizedBox(width: 8),
        OutlinedButton.icon(
          onPressed: _loading ? null : _copy,
          icon: const Icon(Icons.copy_all_outlined),
          label: const Text('复制诊断'),
        ),
      ],
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          const Text('时间显示问题排查用。逐项对照设备与服务端的时间来源，判断偏差出在哪一侧。'),
          const SizedBox(height: 12),
          _card('设备', [
            _row(
              '时区',
              '${now.timeZoneName} (${_formatOffset(now.timeZoneOffset)})',
            ),
            _row('当前时间', _formatDateTime(now)),
          ]),
          _card('服务端', [
            _row(
              '当前时间',
              serverLocal == null ? '未获取' : _formatDateTime(serverLocal),
            ),
            _row('原始时间戳', _serverRaw ?? '未获取'),
          ]),
          _card('时间戳原始值', [
            _row('最近会话', _sessionRequirement ?? '无'),
            _row('updated_at', _sessionRaw ?? '无'),
            _row(
              '解析后（本地）',
              sessionLocal == null ? '无' : _formatDateTime(sessionLocal),
            ),
          ]),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Text(
                _error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
        ],
      ),
    );
  }

  Widget _card(String title, List<Widget> rows) {
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: const TextStyle(fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            ...rows,
          ],
        ),
      ),
    );
  }

  Widget _row(String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 150,
            child: Text(label, style: const TextStyle(color: Colors.grey)),
          ),
          Expanded(child: SelectableText(value)),
        ],
      ),
    );
  }
}

String _formatDateTime(DateTime value) {
  final local = value.toLocal();
  String two(int part) => part.toString().padLeft(2, '0');
  return '${local.year}-${two(local.month)}-${two(local.day)} '
      '${two(local.hour)}:${two(local.minute)}:${two(local.second)} '
      '${_formatOffset(local.timeZoneOffset)}';
}

String _formatOffset(Duration offset) {
  final sign = offset.isNegative ? '-' : '+';
  final total = offset.inMinutes.abs();
  final hours = (total ~/ 60).toString().padLeft(2, '0');
  final minutes = (total % 60).toString().padLeft(2, '0');
  return '$sign$hours:$minutes';
}
