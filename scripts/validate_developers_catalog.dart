import 'dart:io';

import 'package:mychu/models/developers_catalog.dart';

/// Build-time preflight validator for `assets/data/developers.json`.
void main(List<String> args) {
  try {
    if (args.length > 1) {
      throw const FormatException(
        'Usage: dart run validate_developers_catalog.dart [path]',
      );
    }
    final targetPath = args.isEmpty ? DevelopersCatalog.assetPath : args.single;
    final file = File(targetPath);
    if (!file.existsSync()) {
      throw FileSystemException('Developers catalog not found', targetPath);
    }
    final catalog = DevelopersCatalog.parseJson(file.readAsStringSync());
    stdout.writeln(
      'Developers catalog valid: ${catalog.developers.length} developer(s), '
      '${catalog.contributors.length} contributor(s).',
    );
  } on Object catch (error) {
    stderr.writeln('Invalid developers catalog: $error');
    exitCode = 1;
  }
}
