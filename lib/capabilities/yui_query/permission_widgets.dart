import 'package:flutter/material.dart';

import '../../services/host_auth_state.dart';
import '../../services/read_cancellation.dart';
import '../../widgets/adaptive_settings.dart';
import 'permissions.dart';
import 'registry.dart';

Future<YuiAccess?> confirmYuiQuery(
  BuildContext context,
  YuiQuery data,
  String? detail, {
  ReadCancellation? cancellation,
}) async {
  if (cancellation?.isCancelled == true) return null;
  final navigator = Navigator.of(context, rootNavigator: true);
  final route = DialogRoute<YuiAccess>(
    context: context,
    builder:
        (context) => AlertDialog(
          scrollable: true,
          title: Text(
            '允许 Yui 查询${data.label}${detail == null ? '' : '（$detail）'}？',
          ),
          content: Text(
            '将把当前账号的${data.fields}发送给 DeepSeek。结果保留在本机对话中，后续对话可能再次发送，切换账号不会清除记录。\n\n“仅本次”和“拒绝”只对本次查询生效。“允许”将用于此账号今后的${data.label}查询，可在问 Yui 设置中修改。',
          ),
          actions: [
            for (final choice in [
              YuiAccess.once,
              YuiAccess.allow,
              YuiAccess.deny,
            ])
              TextButton(
                onPressed: () => Navigator.pop(context, choice),
                child: Text(choice.label),
              ),
          ],
        ),
  );
  final answer = navigator.push(route);
  var showing = true;
  cancellation?.whenCancelled.then((_) {
    if (showing && navigator.mounted && route.isActive) {
      navigator.removeRoute(route);
    }
  });
  try {
    return await answer;
  } finally {
    showing = false;
  }
}

class YuiPermissionSettings extends StatelessWidget {
  const YuiPermissionSettings({required this.registry, super.key});
  final YuiQueryRegistry registry;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: HostAuthState.snapshot,
    builder: (context, user, _) {
      final owner = user.accountKey;
      if (owner == null || owner.isEmpty) return const SizedBox.shrink();
      return Padding(
        padding: const EdgeInsets.only(bottom: 24),
        child: AdaptiveSettingsSection(
          title: '校园数据授权',
          footer: '仅对当前账号生效。允许查询的数据会发送给 DeepSeek，修改授权不会清除已有对话。',
          children: [
            for (final data in registry.values)
              _PermissionRow(
                key: ValueKey((owner, data)),
                owner: owner,
                data: data,
              ),
          ],
        ),
      );
    },
  );
}

class _PermissionRow extends StatefulWidget {
  const _PermissionRow({
    required super.key,
    required this.owner,
    required this.data,
  });
  final String owner;
  final YuiQuery data;
  @override
  State<_PermissionRow> createState() => _PermissionRowState();
}

class _PermissionRowState extends State<_PermissionRow> {
  late final permissions = YuiPermissions(widget.owner);
  late Future<YuiAccess> choice = permissions.read(widget.data.permissionKey);
  bool saving = false;

  Future<void> change(YuiAccess value) async {
    if (saving || widget.owner != HostAuthState.snapshot.value.accountKey) {
      return;
    }
    setState(() => saving = true);
    try {
      await permissions.save(widget.data.permissionKey, value);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('授权设置保存失败')));
      }
    } finally {
      if (mounted) {
        setState(() {
          saving = false;
          choice = permissions.read(widget.data.permissionKey);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<YuiAccess>(
    future: choice,
    builder:
        (context, snapshot) => ListTile(
          leading: Icon(switch (widget.data.icon) {
            YuiQueryIcon.calendar => Icons.calendar_month_outlined,
            YuiQueryIcon.book => Icons.menu_book_outlined,
            YuiQueryIcon.checklist => Icons.assignment_outlined,
            YuiQueryIcon.search => Icons.search,
          }),
          title: Text(widget.data.label),
          trailing:
              snapshot.hasError
                  ? const Text('读取失败')
                  : DropdownButton<YuiAccess>(
                    value: snapshot.data,
                    underline: const SizedBox.shrink(),
                    items: [
                      for (final value in [YuiAccess.ask, YuiAccess.allow])
                        DropdownMenuItem(
                          value: value,
                          child: Text(value.label),
                        ),
                    ],
                    onChanged:
                        saving || !snapshot.hasData
                            ? null
                            : (value) {
                              if (value != null) change(value);
                            },
                  ),
        ),
  );
}
