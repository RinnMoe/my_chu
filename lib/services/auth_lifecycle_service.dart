import 'dorm_electricity_storage_service.dart';
import 'time_reminder_service.dart';
import 'course_live_activity_service.dart';
import 'host_auth_state.dart';
import 'host_auth_coordinator.dart';
import 'dart:async';

import 'package:flutter/foundation.dart';

import '../capabilities/academic_schedule/classroom_playback_store.dart';
import '../capabilities/academic_schedule/recent_schedule_repository.dart';
import '../capabilities/desktop_widgets/desktop_widget_bridge.dart';
import '../models/account.dart';
import '../services/credential_sync_service.dart';
import '../services/identity_silent_login_service.dart';
import '../services/logging/logger.dart';
import '../services/login_required_notifier.dart';
import '../services/auth_service.dart';
import '../services/saved_login_credential_service.dart';
import '../capabilities/web_view_cookie_coordinator.dart';

enum AuthLifecycleStatus {
  noAccount,
  authenticated,
  retryableFailure,
  manualLoginRequired,
}

class AuthLifecycleResult {
  final AuthLifecycleStatus status;
  final IdentityRecoveryOutcome? recoveryOutcome;
  final String message;
  final String? accountKey;

  const AuthLifecycleResult({
    required this.status,
    this.recoveryOutcome,
    this.message = '',
    this.accountKey,
  });

  bool get isAuthenticated => status == AuthLifecycleStatus.authenticated;
}

/// Owns the host-level transition between no account, restored identity,
/// silent recovery and interactive login. Business applications never call it
/// to obtain cookies; they use CampusSession or host capabilities instead.
class AuthLifecycleService {
  /// Test seam for observing that successful restore starts warm-up without
  /// contacting campus services from a unit test.
  @visibleForTesting
  static void Function(String accountKey)? debugWarmup;

  /// 生产环境延后预热，避免和首屏 Focus 争用网络；测试在 debugReset 中清零。
  @visibleForTesting
  static Duration warmupDelay = const Duration(seconds: 2);

  /// Test seam for exercising the profile sign-out page without real host
  /// cleanup. Production callers leave this unset.
  @visibleForTesting
  static Future<void> Function()? debugSignOut;

  @visibleForTesting
  static void debugReset() {
    debugWarmup = null;
    debugSignOut = null;
    warmupDelay = Duration.zero;
  }

  static Future<AuthLifecycleResult> restore() => _restore(warmUp: true);

  /// Revalidates the root identity after the app returns to the foreground
  /// without restarting unrelated account-scoped background warm-up work.
  static Future<AuthLifecycleResult> restoreForResume() =>
      _restore(warmUp: false);

  static Future<AuthLifecycleResult> _restore({required bool warmUp}) async {
    final account = await AuthService.getCurrentAccount();
    if (account == null) {
      CredentialSyncService.cancel();
      return const AuthLifecycleResult(status: AuthLifecycleStatus.noAccount);
    }

    final probe = await IdentitySilentLoginService.probeCurrentSession(
      accountKey: account.accountKey,
    );
    switch (probe) {
      case IdentityProbeStatus.authenticated:
        if (warmUp) _startCoreWarmup(account.accountKey);
        return AuthLifecycleResult(
          status: AuthLifecycleStatus.authenticated,
          accountKey: account.accountKey,
          message: '统一身份会话已恢复',
        );
      case IdentityProbeStatus.indeterminate:
        return AuthLifecycleResult(
          status: AuthLifecycleStatus.retryableFailure,
          accountKey: account.accountKey,
          message: '暂时无法确认统一身份登录状态，请检查网络后重试。',
        );
      case IdentityProbeStatus.unauthenticated:
        break;
    }

    final recovery = await IdentitySilentLoginService.tryRecover(
      accountKey: account.accountKey,
    );
    if (recovery.isSuccess) {
      final current = await AuthService.getCurrentAccount();
      if (current == null || current.accountKey != account.accountKey) {
        return const AuthLifecycleResult(
          status: AuthLifecycleStatus.retryableFailure,
          message: '账号状态已变化，请重试。',
        );
      }
      if (warmUp) _startCoreWarmup(current.accountKey);
      return AuthLifecycleResult(
        status: AuthLifecycleStatus.authenticated,
        accountKey: current.accountKey,
        recoveryOutcome: recovery.outcome,
        message: '统一身份会话已自动恢复',
      );
    }

    switch (recovery.outcome) {
      case IdentityRecoveryOutcome.networkError:
      case IdentityRecoveryOutcome.coolingDown:
        return AuthLifecycleResult(
          status: AuthLifecycleStatus.retryableFailure,
          accountKey: account.accountKey,
          recoveryOutcome: recovery.outcome,
          message: '暂时无法恢复统一身份登录状态，请稍后重试。',
        );
      case IdentityRecoveryOutcome.noSavedCredential:
      case IdentityRecoveryOutcome.captchaRequired:
      case IdentityRecoveryOutcome.invalidCredential:
        await DesktopWidgetSyncService.clearSchedule();
        return AuthLifecycleResult(
          status: AuthLifecycleStatus.manualLoginRequired,
          accountKey: account.accountKey,
          recoveryOutcome: recovery.outcome,
          message: _manualLoginMessage(recovery.outcome),
        );
      case IdentityRecoveryOutcome.success:
        // Handled above; keeping the branch makes future enum additions
        // compiler-visible.
        return AuthLifecycleResult(
          status: AuthLifecycleStatus.retryableFailure,
          accountKey: account.accountKey,
          recoveryOutcome: recovery.outcome,
          message: '账号恢复状态异常，请重试。',
        );
    }
  }

  static Future<AuthLifecycleResult> retryRestore() => restore();

  /// Starts non-blocking account-scoped warm-up after local account restore
  /// and the privacy gate. Requests still validate and recover credentials
  /// through CampusSession when a service is actually used.
  ///
  /// 首屏与首页 Focus 优先：预热换票延后两秒，避免和首屏数据争用网络与
  /// 同一服务的换票单飞槽位。测试注入的 [debugWarmup] 保持同步执行。
  static void warmUpPersistedAccount(String accountKey) {
    if (debugWarmup != null || warmupDelay <= Duration.zero) {
      _startCoreWarmup(accountKey);
      return;
    }
    unawaited(
      Future<void>.delayed(warmupDelay).then((_) {
        _startCoreWarmup(accountKey);
      }),
    );
  }

  /// Clears platform WebView cookies before the UI enters interactive login.
  /// A reset failure is logged but must not prevent the user from opening the
  /// manual login page.
  static Future<void> prepareInteractiveLogin() async {
    try {
      await WebViewCookieCoordinator.resetCookies();
    } catch (error, diagnosticStack) {
      AppLogger.error(
        error,
        stackTrace: diagnosticStack,
        context: '进入手动登录前清理 WebView cookies 失败 (${error.runtimeType})',
      );
    }
  }

  /// Installs a newly confirmed interactive identity and starts only the
  /// account-scoped, non-blocking core warm-up.
  static Future<void> installInteractiveAccount(
    Account account, {
    String? rootIdentityCookies,
  }) async {
    if (HostAuthState.snapshot.value.status == HostAuthStatus.storageError) {
      throw const CampusAuthenticationRequired(HostAuthStatus.storageError);
    }
    // Remove the previous identity's private schedule before persisting the
    // newly confirmed account.
    await DesktopWidgetSyncService.clearSchedule();
    await RecentScheduleRepository.instance.clear();
    try {
      await ClassroomPlaybackStore.clearAll();
    } catch (diagnosticError, diagnosticStack) {
      AppLogger.error(
        diagnosticError,
        stackTrace: diagnosticStack,
        context: '清理课堂回放进度失败',
      );
    }
    try {
      await TimeReminderService.clearAll();
    } catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
    }
    // The course activity belongs to the previous identity as well: invalidate
    // its generation before the new account is persisted.
    try {
      await CourseLiveActivityService.clearAll();
    } catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
    }
    // Saved passwords are host-scoped rather than Account-scoped. Clear the
    // previous user's value before replacing the active account; the login
    // page may save the newly captured password immediately afterwards.
    await SavedLoginCredentialService.clearCredential();
    final current = await AuthService.getCurrentAccount();
    if (current != null && current.accountKey != account.accountKey) {
      AppLogger.clear();
    }
    if (current?.accountKey == account.accountKey &&
        rootIdentityCookies != null) {
      // An interactive login is an explicit identity reset: drop every derived
      // service credential so the user starts from the freshly confirmed root
      // session instead of inheriting sessions from the previous one.
      await AuthService.replaceIdentityCookies(
        account.accountKey,
        rootIdentityCookies,
        resetDerivedSessions: true,
      );
      await AuthService.patchAccount(account.accountKey, (_) => account);
    } else {
      await AuthService.addAccount(
        account,
        rootIdentityCookies: rootIdentityCookies,
      );
    }
    LoginRequiredNotifier.resetAfterLogin();
    await HostAuthCoordinator.accountInstalled();
    _startCoreWarmup(account.accountKey);
  }

  static void _startCoreWarmup(String accountKey) {
    final warmup = debugWarmup;
    if (warmup != null) {
      warmup(accountKey);
      return;
    }
    unawaited(CredentialSyncService.startForAccount(accountKey));
  }

  static String _manualLoginMessage(IdentityRecoveryOutcome outcome) {
    return switch (outcome) {
      IdentityRecoveryOutcome.captchaRequired => '统一身份认证需要验证码，请手动登录。',
      IdentityRecoveryOutcome.invalidCredential => '保存的登录信息已失效，请手动登录。',
      IdentityRecoveryOutcome.noSavedCredential => '没有可用的自动登录信息，请手动登录。',
      _ => '请手动完成统一身份认证。',
    };
  }

  /// Performs account/session cleanup and the platform WebView boundary in a
  /// single host operation. The low-level AuthService remains usable by tests
  /// and storage callers, but UI sign-out goes through this method.
  static Future<void> signOut() async {
    final override = debugSignOut;
    if (override != null) return override();
    HostAuthCoordinator.signedOut();
    final clearElectricity = DormElectricityStorageService()
        .clearForSignOut()
        .then<Object?>((_) => null, onError: (Object error) => error);
    CredentialSyncService.cancel();
    final clearWidgetFuture = DesktopWidgetSyncService.clearSchedule();
    // The session fence is invalidated synchronously at operation entry. The
    // first platform reset also advances cookieManagerEpoch immediately, but
    // its final barrier is repeated after account persistence cleanup below.
    final clearFuture = AuthService.clearAll();
    try {
      await RecentScheduleRepository.instance.clear();
    } catch (error, diagnosticStack) {
      AppLogger.error(
        error,
        stackTrace: diagnosticStack,
        context: '退出登录清理最近课表失败 (${error.runtimeType})',
      );
    }
    try {
      await ClassroomPlaybackStore.clearAll();
    } catch (diagnosticError, diagnosticStack) {
      AppLogger.error(
        diagnosticError,
        stackTrace: diagnosticStack,
        context: '清理课堂回放进度失败',
      );
    }
    final initialResetFuture = WebViewCookieCoordinator.resetCookies();
    try {
      await TimeReminderService.clearAll();
    } catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
    }
    // Invalidate the course activity generation first, then rescind its
    // notification, alarms and plan snapshot.
    try {
      await CourseLiveActivityService.clearAll();
    } catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
    }
    try {
      await clearFuture;
    } catch (error, diagnosticStack) {
      AppLogger.error(
        error,
        stackTrace: diagnosticStack,
        context: '退出登录清理账号失败 (${error.runtimeType})',
      );
      // A cleanup step can fail after the account itself was removed. Only
      // surface a failure when the account is still present; otherwise the
      // sign-out is complete from the user's perspective.
      if (await AuthService.getCurrentAccount() != null) rethrow;
    } finally {
      try {
        await clearWidgetFuture;
        await DesktopWidgetSyncService.clearSchedule();
      } catch (error, diagnosticStack) {
        AppLogger.error(
          error,
          stackTrace: diagnosticStack,
          context: '退出登录清理桌面课表小组件失败 (${error.runtimeType})',
        );
      }
      try {
        await initialResetFuture;
      } catch (diagnosticError, diagnosticStack) {
        AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
        // Always attempt the post-clear barrier even if the first reset failed.
      }
      try {
        await WebViewCookieCoordinator.resetCookies(finalBarrier: true);
      } catch (error, diagnosticStack) {
        AppLogger.error(
          error,
          stackTrace: diagnosticStack,
          context: '退出登录清理 WebView cookies 失败 (${error.runtimeType})',
        );
      }
    }
    LoginRequiredNotifier.markPromptDismissed();
    // The first signedOut() runs before persistence cleanup. A page rebuilt in
    // that window can read the old account and keep showing it; publish a
    // second guest snapshot after cleanup so listeners reload the final state.
    HostAuthCoordinator.signedOut();
    final electricityFailure = await clearElectricity;
    if (electricityFailure != null) {
      AppLogger.error(electricityFailure, context: '退出登录清理电费记录失败');
      // Same rule as the account cleanup above: a step that fails after the
      // account itself was removed is not a failed sign-out for the user.
      if (await AuthService.getCurrentAccount() != null) {
        throw StateError('dorm_electricity_storage');
      }
    }
    // Explicit sign-out is one of the documented reset points for diagnostics.
    AppLogger.clear();
  }
}
