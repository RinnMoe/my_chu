import 'dart:convert';
import 'dart:io';

import 'package:mychu/services/supabase/supabase_project_config.dart';

/// Preflight only: never print a configuration value or embed private keys.
void main(List<String> args) {
  try {
    if (args.length != 1) throw const FormatException();
    final config = jsonDecode(File(args.single).readAsStringSync());
    if (config is! Map<String, dynamic>) throw const FormatException();
    const allowed = {
      'MYCHU_SUPABASE_URL',
      'MYCHU_SUPABASE_PUBLISHABLE_KEY',
      'MYCHU_SUPABASE_ANON_KEY',
      'MYCHU_PRIVACY_BASE_URL',
    };
    if (config.keys.any((key) => !allowed.contains(key))) {
      throw const FormatException();
    }
    final url = config['MYCHU_SUPABASE_URL'];
    final key =
        config['MYCHU_SUPABASE_PUBLISHABLE_KEY'] ??
        config['MYCHU_SUPABASE_ANON_KEY'];
    if (url is! String ||
        key is! String ||
        SupabaseEndpointConfig.tryParse(url: url, anonKey: key) == null) {
      throw const FormatException();
    }
    // Even shadowed legacy keys must not leak into the compiled binary.
    final legacy = config['MYCHU_SUPABASE_ANON_KEY'];
    if (legacy != null &&
        (legacy is! String || SupabaseEndpointConfig.isPrivateKey(legacy))) {
      throw const FormatException();
    }
    stdout.writeln('Supabase build configuration valid.');
  } on Object {
    stderr.writeln(
      'Invalid Supabase build config: use a project origin and a public client key; '
      'MYCHU_APP_CONTENT_BACKEND and MYCHU_ANNOUNCEMENT_FALLBACK are no longer '
      'accepted because content has a single data source. Private keys are forbidden.',
    );
    exitCode = 1;
  }
}
