import 'package:flutter/material.dart';
import '../pages/login_page.dart';
import '../services/auth_lifecycle_service.dart';
import '../services/host_auth_coordinator.dart';
import '../services/host_auth_state.dart';
import '../services/privacy_agreement_service.dart';

/// Single host route; cancellation keeps the caller and its state alive.
class HostLogin {
  @visibleForTesting
  static Widget Function(BuildContext, VoidCallback)? debugLoginBuilder;
  @visibleForTesting
  static Future<void> Function()? debugPrepare;
  static Future<bool>? _pending;
  static Future<bool> open(BuildContext context) =>
      _pending ??= _open(context).whenComplete(() => _pending = null);

  static bool get _storageUnavailable =>
      HostAuthState.snapshot.value.status == HostAuthStatus.storageError;

  static Future<bool> _open(BuildContext context) async {
    if (!await PrivacyAgreementService.isAccepted() || !context.mounted) {
      return false;
    }
    if (_storageUnavailable) {
      // 账号存储读写失败时先重试一次；仍失败则明确告知，而不是静默无响应。
      await HostAuthCoordinator.retry();
      if (!context.mounted) return false;
      if (_storageUnavailable) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          const SnackBar(content: Text('账号存储暂时不可用，无法登录，请重启应用后重试')),
        );
        return false;
      }
    }
    await (debugPrepare ?? AuthLifecycleService.prepareInteractiveLogin)();
    if (!context.mounted) return false;
    final result = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (loginContext) {
          void completed() => Navigator.of(loginContext).pop(true);
          return debugLoginBuilder?.call(loginContext, completed) ??
              LoginPage(onLoginSuccess: completed);
        },
      ),
    );
    return result == true;
  }
}
