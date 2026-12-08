import "package:geolocator/geolocator.dart";

import "../campus_places/campus_places.dart";
import '../../services/logging/logger.dart';

/// 用户定位获取结果状态。
enum CampusUserLocationStatus { located, denied, serviceUnavailable }

/// 一次用户定位获取结果（WGS84 坐标）。
class CampusUserLocationResult {
  final CampusUserLocationStatus status;
  final CampusCoordinate? coordinate;

  const CampusUserLocationResult(this.status, [this.coordinate]);
}

/// SDK 无关的用户定位能力：权限请求 + 获取 WGS84 当前位置。
///
/// 仅由地图页在用户主动点击定位时调用，不启动后台定位。
class CampusUserLocationService {
  final Future<LocationPermission> Function() checkPermission;
  final Future<LocationPermission> Function() requestPermission;
  final Future<Position> Function() getPosition;

  CampusUserLocationService({
    Future<LocationPermission> Function()? checkPermission,
    Future<LocationPermission> Function()? requestPermission,
    Future<Position> Function()? getPosition,
  }) : checkPermission = checkPermission ?? Geolocator.checkPermission,
       requestPermission = requestPermission ?? Geolocator.requestPermission,
       getPosition = getPosition ?? _defaultGetPosition;

  static Future<Position> _defaultGetPosition() =>
      Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
        ),
      );

  Future<CampusUserLocationResult> acquire() async {
    try {
      var permission = await checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await requestPermission();
      }
      if (permission != LocationPermission.whileInUse &&
          permission != LocationPermission.always) {
        return const CampusUserLocationResult(CampusUserLocationStatus.denied);
      }
      final position = await getPosition();
      final coordinate = CampusCoordinate(
        longitude: position.longitude,
        latitude: position.latitude,
      );
      if (!coordinate.isValidWgs84 || coordinate.isOrigin) {
        return const CampusUserLocationResult(
          CampusUserLocationStatus.serviceUnavailable,
        );
      }
      return CampusUserLocationResult(
        CampusUserLocationStatus.located,
        coordinate,
      );
    } catch (diagnosticError, diagnosticStack) {
      AppLogger.error(diagnosticError, stackTrace: diagnosticStack);
      return const CampusUserLocationResult(
        CampusUserLocationStatus.serviceUnavailable,
      );
    }
  }
}
