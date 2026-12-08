import 'package:flutter_test/flutter_test.dart';
import 'package:mychu/services/development_mode_service.dart';

void main() {
  group('developmentFlagForBuild', () {
    test('debug 构建暴露 DEV 可见性', () {
      expect(developmentFlagForBuild(debugBuild: true), DevelopmentFlag.dev);
    });

    test('release 构建不暴露 DEV 可见性', () {
      expect(developmentFlagForBuild(debugBuild: false), DevelopmentFlag.none);
    });
  });

  group('DevelopmentFlag', () {
    test('beta 独立于 dev，正式构建仍可见 beta 应用', () {
      expect(DevelopmentFlag.beta, isNot(DevelopmentFlag.dev));
      expect(DevelopmentFlag.values, contains(DevelopmentFlag.beta));
    });
  });
}
