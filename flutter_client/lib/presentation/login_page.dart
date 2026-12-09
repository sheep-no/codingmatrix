import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../application/auth_controller.dart';
import '../infrastructure/auth/login_draft_store.dart';

class LoginPage extends ConsumerStatefulWidget {
  const LoginPage({super.key});

  @override
  ConsumerState<LoginPage> createState() => _LoginPageState();
}

class _LoginPageState extends ConsumerState<LoginPage> {
  final _formKey = GlobalKey<FormState>();
  final _emailController = TextEditingController();
  final _passwordController = TextEditingController();
  final _baseUrlController = TextEditingController();
  late final String _defaultBaseUrl;
  bool _obscurePassword = true;
  // Keep the form quiet until the first submit. Validating on the very first
  // focus interaction made an untouched password field show a red error.
  bool _showValidation = false;
  // 程序性回填草稿时不应清除刚显示的过期提示，只有用户输入/自动填充才清。
  bool _restoringDraft = false;

  @override
  void initState() {
    super.initState();
    _defaultBaseUrl = _initialBaseUrl(
      ref.read(cloudAuthClientProvider).baseUrl,
    );
    _baseUrlController.text = _defaultBaseUrl;
    // 监听 controller 而非仅依赖输入框的 onChanged：密码管理器/系统自动填充
    // 直接写入文本时不会触发 onChanged，红字会一直残留。
    _emailController.addListener(_clearAuthError);
    _passwordController.addListener(_clearAuthError);
    _baseUrlController.addListener(_clearAuthError);
    _loadDraft();
  }

  void _clearAuthError() {
    if (_restoringDraft) return;
    ref.read(authControllerProvider.notifier).clearError();
  }

  String _initialBaseUrl(String configured) {
    final mobile =
        defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS;
    if (mobile && configured == 'http://127.0.0.1:8080') return '';
    return configured;
  }

  Future<void> _loadDraft() async {
    final draft = await ref.read(loginDraftStoreProvider).read();
    if (!mounted || draft == null) return;
    _restoringDraft = true;
    setState(() {
      final baseUrl = _baseUrlController.text.trim();
      if (draft.baseUrl.isNotEmpty &&
          (baseUrl.isEmpty || baseUrl == _defaultBaseUrl)) {
        _baseUrlController.text = draft.baseUrl;
      }
      if (draft.email.isNotEmpty && _emailController.text.trim().isEmpty) {
        _emailController.text = draft.email;
      }
    });
    _restoringDraft = false;
  }

  @override
  void dispose() {
    _emailController.removeListener(_clearAuthError);
    _passwordController.removeListener(_clearAuthError);
    _baseUrlController.removeListener(_clearAuthError);
    _emailController.dispose();
    _passwordController.dispose();
    _baseUrlController.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (!_showValidation) {
      setState(() => _showValidation = true);
    }
    if (!(_formKey.currentState?.validate() ?? false)) {
      return;
    }
    final email = _emailController.text.trim();
    final serviceUrl = _baseUrlController.text.trim();
    await ref
        .read(loginDraftStoreProvider)
        .save(baseUrl: serviceUrl, email: email);
    if (!mounted) return;
    await ref
        .read(authControllerProvider.notifier)
        .login(
          email: email,
          password: _passwordController.text,
          serviceUrl: serviceUrl,
        );
  }

  @override
  Widget build(BuildContext context) {
    final auth = ref.watch(authControllerProvider);
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 440),
              child: Card(
                child: Padding(
                  padding: const EdgeInsets.all(28),
                  child: Form(
                    key: _formKey,
                    autovalidateMode: _showValidation
                        ? AutovalidateMode.onUserInteraction
                        : AutovalidateMode.disabled,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Container(
                          width: 56,
                          height: 56,
                          decoration: BoxDecoration(
                            color: Theme.of(context)
                                .colorScheme
                                .primaryContainer,
                            borderRadius: BorderRadius.circular(16),
                          ),
                          child: Icon(
                            Icons.auto_awesome,
                            color: Theme.of(context)
                                .colorScheme
                                .onPrimaryContainer,
                            size: 28,
                          ),
                        ),
                        const SizedBox(height: 20),
                        Text(
                          'CodingMatrix Agent',
                          style: Theme.of(context).textTheme.headlineSmall,
                        ),
                        const SizedBox(height: 8),
                        Text(
                          '登录云端工作台',
                          style: Theme.of(context).textTheme.bodyMedium,
                        ),
                        const SizedBox(height: 24),
                        TextFormField(
                          key: const Key('baseUrlField'),
                          controller: _baseUrlController,
                          decoration: const InputDecoration(
                            prefixIcon: Icon(Icons.link),
                            labelText: 'API Base URL',
                            helperText: '云端服务地址，真机请填写可访问的域名或 IP',
                          ),
                          validator: (value) =>
                              value == null || value.trim().isEmpty
                              ? '请输入 API 地址'
                              : null,
                        ),
                        const SizedBox(height: 12),
                        TextFormField(
                          key: const Key('emailField'),
                          controller: _emailController,
                          keyboardType: TextInputType.emailAddress,
                          decoration: const InputDecoration(
                            prefixIcon: Icon(Icons.mail_outline),
                            labelText: '邮箱',
                          ),
                          validator: (value) =>
                              value == null || !value.contains('@')
                              ? '请输入有效邮箱'
                              : null,
                        ),
                        const SizedBox(height: 12),
                        TextFormField(
                          key: const Key('passwordField'),
                          controller: _passwordController,
                          obscureText: _obscurePassword,
                          decoration: InputDecoration(
                            prefixIcon: const Icon(Icons.lock_outline),
                            labelText: '密码',
                            suffixIcon: IconButton(
                              tooltip: _obscurePassword ? '显示密码' : '隐藏密码',
                              onPressed: () => setState(() {
                                _obscurePassword = !_obscurePassword;
                              }),
                              icon: Icon(
                                _obscurePassword
                                    ? Icons.visibility_outlined
                                    : Icons.visibility_off_outlined,
                              ),
                            ),
                          ),
                          onFieldSubmitted: (_) => _submit(),
                          validator: (value) =>
                              value == null || value.isEmpty ? '请输入密码' : null,
                        ),
                        if (auth.errorMessage != null) ...[
                          const SizedBox(height: 12),
                          Container(
                            key: const Key('loginError'),
                            padding: const EdgeInsets.all(12),
                            decoration: BoxDecoration(
                              color: Theme.of(context)
                                  .colorScheme
                                  .errorContainer,
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: Text(
                              auth.errorMessage!,
                              style: TextStyle(
                                color: Theme.of(context)
                                    .colorScheme
                                    .onErrorContainer,
                              ),
                            ),
                          ),
                        ],
                        const SizedBox(height: 20),
                        FilledButton(
                          key: const Key('loginButton'),
                          onPressed: auth.isLoading ? null : _submit,
                          child: auth.isLoading
                              ? const Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    SizedBox(
                                      width: 18,
                                      height: 18,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                      ),
                                    ),
                                    SizedBox(width: 10),
                                    Text('登录'),
                                  ],
                                )
                              : const Text('登录'),
                        ),
                        TextButton(
                          onPressed: auth.isLoading
                              ? null
                              : () => ref
                                    .read(authControllerProvider.notifier)
                                    .logout(),
                          child: const Text('清除本地会话'),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
