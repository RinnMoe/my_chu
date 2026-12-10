import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../../services/auth_service.dart';
import 'friend_schedule_format.dart';

/// Captures the campus identity a share generation started under.
///
/// The share-source token is account-scoped, so a
/// logout or account replacement during generation must stop the operation
/// instead of attaching the previous account's identity to a new share.
class FriendScheduleShareFence {
  const FriendScheduleShareFence({
    required this.accountKey,
    required this.sessionRevision,
  });

  final String accountKey;
  final int sessionRevision;

  bool isStillValid(String currentAccountKey) =>
      currentAccountKey == accountKey &&
      AuthService.sessionRevision == sessionRevision;
}

/// Account-scoped opaque share identity.
///
/// `share_source.<accountKey>` is opaque metadata scoped to one campus account;
/// login and logout preserve the token for that account.
class FriendScheduleShareIdentity {
  const FriendScheduleShareIdentity._();

  static final RegExp _token = RegExp(r'^[A-Za-z0-9_-]{8,64}$');

  static Future<String> shareSourceId(String accountKey) async {
    final preferences = await SharedPreferences.getInstance();
    final key = friendScheduleShareSourceKey(accountKey);
    final existing = preferences.getString(key);
    if (existing != null && _token.hasMatch(existing)) return existing;
    final created = friendScheduleRandomToken();
    await preferences.setString(key, created);
    return created;
  }

  static FriendScheduleShareFence beginFence(String accountKey) =>
      FriendScheduleShareFence(
        accountKey: accountKey,
        sessionRevision: AuthService.sessionRevision,
      );
}

/// The last explicitly selected timetable source, remembered per device.
class FriendScheduleFriendSelection {
  const FriendScheduleFriendSelection({
    required this.friendId,
    required this.semesterKey,
  });

  final String friendId;
  final String semesterKey;

  @override
  bool operator ==(Object other) =>
      other is FriendScheduleFriendSelection &&
      other.friendId == friendId &&
      other.semesterKey == semesterKey;

  @override
  int get hashCode => Object.hash(friendId, semesterKey);
}

/// Device-level source preference.
///
/// Only an explicit user selection is stored. A missing or invalid value falls
/// back to the personal source; nothing here is account scoped.
class FriendScheduleDevicePreferences {
  const FriendScheduleDevicePreferences._();

  static Future<String?> readLastSource() async {
    final preferences = await SharedPreferences.getInstance();
    final value = preferences.getString(friendScheduleLastSourceKey)?.trim();
    if (value == null || value.isEmpty) return null;
    return value;
  }

  static Future<void> writeLastSource(String source) async {
    final preferences = await SharedPreferences.getInstance();
    await preferences.setString(friendScheduleLastSourceKey, source);
  }

  static Future<FriendScheduleFriendSelection?> readLastFriend() async {
    final preferences = await SharedPreferences.getInstance();
    final raw = preferences.getString('$friendScheduleLastSourceKey.friend');
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final friendId = decoded['friendId'];
      final semesterKey = decoded['semesterKey'];
      if (friendId is! String || semesterKey is! String) return null;
      if (friendId.isEmpty || semesterKey.isEmpty) return null;
      return FriendScheduleFriendSelection(
        friendId: friendId,
        semesterKey: semesterKey,
      );
    } on FormatException {
      return null;
    }
  }

  static Future<void> writeLastFriend(
    FriendScheduleFriendSelection selection,
  ) async {
    final preferences = await SharedPreferences.getInstance();
    await preferences.setString(
      '$friendScheduleLastSourceKey.friend',
      jsonEncode({
        'friendId': selection.friendId,
        'semesterKey': selection.semesterKey,
      }),
    );
  }

  static Future<void> clearLastFriend() async {
    final preferences = await SharedPreferences.getInstance();
    await preferences.remove('$friendScheduleLastSourceKey.friend');
  }
}
