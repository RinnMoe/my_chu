import 'package:shared_preferences/shared_preferences.dart';

import '../../services/logging/logger.dart';

/// Device-wide introduction, independent of API keys, accounts and history.
abstract final class ChatDemoOnboarding {
  static const _completed = 'mychu.ai.assistant.onboarding.v1';
  static const view = '?view=onboarding';

  static Future<bool> shouldShow() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getBool(_completed) != true;
    } on Object catch (error, stack) {
      AppLogger.error(error, stackTrace: stack);
      return true;
    }
  }

  static bool isCompletion({
    required String entry,
    required String target,
    required bool isMainFrame,
  }) => isMainFrame && target == '$entry$view-complete';

  static Future<void> complete() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!await prefs.setBool(_completed, true)) {
        throw StateError('Could not save Yui onboarding completion');
      }
    } on Object catch (error, stack) {
      // Storage failure must not block access to chat.
      AppLogger.error(error, stackTrace: stack);
    }
  }
}
