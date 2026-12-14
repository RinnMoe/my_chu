import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../models/developers_catalog.dart';
import '../services/logging/logger.dart';

/// Loads and caches the bundled `assets/data/developers.json` catalog.
abstract final class DevelopersCatalogData {
  static DevelopersCatalog? _cached;

  static DevelopersCatalog? get cached => _cached;

  static Future<DevelopersCatalog> load({AssetBundle? bundle}) async {
    if (bundle == null && _cached != null) {
      return _cached!;
    }
    try {
      final raw = await (bundle ?? rootBundle).loadString(
        DevelopersCatalog.assetPath,
      );
      final parsed = DevelopersCatalog.parseJson(raw);
      if (bundle == null) {
        _cached = parsed;
      }
      return parsed;
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace);
      return const DevelopersCatalog.empty();
    }
  }

  @visibleForTesting
  static void resetCache() {
    _cached = null;
  }
}
