import 'package:flutter/material.dart';

import '../../capabilities/accounts/account_provider.dart';
import '../../capabilities/second_classroom_account_capability.dart';
import 'second_classroom_account_page.dart';

/// Feature account provider for the independent second-classroom site account.
class SecondClassroomAccountProvider implements AccountProvider {
  SecondClassroomAccountProvider({SecondClassroomAccountCapability? capability})
    : _capabilityOverride = capability;

  static const String providerId = 'account.second_classroom';
  static const String logoutConfirmationMessage =
      '将清除本机保存的账号与登录状态，不影响校园账号。';

  final SecondClassroomAccountCapability? _capabilityOverride;

  SecondClassroomAccountCapability get _capability =>
      _capabilityOverride ?? SecondClassroomAccountCapability.current;

  @override
  String get id => providerId;

  @override
  String get name => '第二课堂账号';

  @override
  IconData get icon => Icons.volunteer_activism_outlined;

  @override
  bool get visible => true;

  @override
  String get logoutMessage => logoutConfirmationMessage;

  @override
  Listenable get changes => _capability.changes;

  @override
  Future<AccountSummary> read() async {
    final state = await _capability.readStatus();
    if (!state.isAuthenticated) {
      return const AccountSummary(AccountStatus.signedOut);
    }
    return AccountSummary(
      AccountStatus.available,
      displayName:
          state.savedUsername != null
              ? SecondClassroomAccountCapability.maskUsername(
                state.savedUsername!,
              )
              : '已登录',
      hasIdentity: true,
    );
  }

  @override
  Future<void> restore() async {}

  @override
  Future<void> open(BuildContext context) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => SecondClassroomAccountPage(capability: _capability),
      ),
    );
  }

  @override
  Future<void> logout() => _capability.signOut();
}
