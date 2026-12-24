import 'package:flutter/material.dart';

/// 第二课堂独立账号登录表单（主页未登录态与账号管理页共用）。
class SecondClassroomLoginForm extends StatefulWidget {
  const SecondClassroomLoginForm({
    super.key,
    required this.accountController,
    required this.passwordController,
    required this.rememberCredentials,
    required this.onRememberChanged,
    required this.busy,
    required this.onSubmit,
    this.errorText,
    this.submitLabel = '登录',
    this.footer,
  });

  final TextEditingController accountController;
  final TextEditingController passwordController;
  final bool rememberCredentials;
  final ValueChanged<bool> onRememberChanged;
  final bool busy;
  final VoidCallback onSubmit;
  final String? errorText;
  final String submitLabel;
  final Widget? footer;

  @override
  State<SecondClassroomLoginForm> createState() =>
      _SecondClassroomLoginFormState();
}

class _SecondClassroomLoginFormState extends State<SecondClassroomLoginForm> {
  final _formKey = GlobalKey<FormState>();

  void _submit() {
    if (widget.busy || !(_formKey.currentState?.validate() ?? false)) return;
    widget.onSubmit();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Form(
      key: _formKey,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextFormField(
            controller: widget.accountController,
            textInputAction: TextInputAction.next,
            autofillHints: const [AutofillHints.username],
            decoration: const InputDecoration(
              labelText: '账号',
              prefixIcon: Icon(Icons.person_outline),
            ),
            validator:
                (value) =>
                    value == null || value.trim().isEmpty ? '请输入账号' : null,
          ),
          const SizedBox(height: 16),
          TextFormField(
            controller: widget.passwordController,
            obscureText: true,
            textInputAction: TextInputAction.done,
            autofillHints: const [AutofillHints.password],
            onFieldSubmitted: (_) => _submit(),
            decoration: const InputDecoration(
              labelText: '密码',
              prefixIcon: Icon(Icons.lock_outline),
            ),
            validator:
                (value) => value == null || value.isEmpty ? '请输入密码' : null,
          ),
          const SizedBox(height: 4),
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            controlAffinity: ListTileControlAffinity.leading,
            value: widget.rememberCredentials,
            onChanged:
                widget.busy
                    ? null
                    : (value) => widget.onRememberChanged(value ?? true),
            title: const Text('记住密码'),
          ),
          if (widget.errorText != null) ...[
            const SizedBox(height: 8),
            Text(
              widget.errorText!,
              style: TextStyle(color: theme.colorScheme.error),
            ),
          ],
          const SizedBox(height: 16),
          FilledButton(
            onPressed: widget.busy ? null : _submit,
            child:
                widget.busy
                    ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                    : Text(widget.submitLabel),
          ),
          if (widget.footer case final footer?) ...[
            const SizedBox(height: 12),
            footer,
          ],
        ],
      ),
    );
  }
}
