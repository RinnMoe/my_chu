import 'dart:convert';

import 'package:flutter/services.dart';

const weishuiBusAssetPath = 'assets/weishui_bus/schedules.json';

const _schemaVersion = 1;
const _weekdayNames = ['周一', '周二', '周三', '周四', '周五', '周六', '周日'];
final _routeIdPattern = RegExp(r'^[a-z0-9][a-z0-9_]*$');
final _timePattern = RegExp(r'^(?:[01]\d|2[0-3]):[0-5]\d$');

Never _invalid(String reason) =>
    throw FormatException('Invalid Weishui bus timetable: $reason');

Map<String, dynamic> _object(Object? value, String field) {
  if (value is Map<String, dynamic>) return value;
  _invalid('$field must be an object');
}

List<Object?> _array(Object? value, String field) {
  if (value is List<Object?>) return value;
  _invalid('$field must be an array');
}

String _nonEmptyText(Map<String, dynamic> value, String field) {
  final text = value[field];
  if (text is! String || text.isEmpty || text.trim() != text) {
    _invalid('$field must be non-empty text');
  }
  return text;
}

int _parseMinutes(String text) {
  if (!_timePattern.hasMatch(text)) {
    _invalid('departures must use 24-hour HH:mm');
  }
  return int.parse(text.substring(0, 2)) * 60 + int.parse(text.substring(3, 5));
}

String _formatWeekdayLabel(List<int> weekdays) {
  final sorted = weekdays.toList()..sort();
  if (sorted.length == 1) return _weekdayNames[sorted.first - 1];
  var contiguous = true;
  for (var i = 1; i < sorted.length; i++) {
    if (sorted[i] != sorted[i - 1] + 1) {
      contiguous = false;
      break;
    }
  }
  if (contiguous) {
    return '${_weekdayNames[sorted.first - 1]}至${_weekdayNames[sorted.last - 1]}';
  }
  return sorted.map((day) => _weekdayNames[day - 1]).join('、');
}

class WeishuiBusServiceDay {
  const WeishuiBusServiceDay._({
    required this.weekdays,
    required this.departures,
  });

  final List<int> weekdays;
  final List<int> departures;

  String get label => _formatWeekdayLabel(weekdays);
}

class WeishuiBusRoute {
  const WeishuiBusRoute._({
    required this.id,
    required this.origin,
    required this.destination,
    required this.serviceDays,
    required Map<int, List<int>> departuresByWeekday,
  }) : _departuresByWeekday = departuresByWeekday;

  final String id;
  final String origin;
  final String destination;
  final List<WeishuiBusServiceDay> serviceDays;
  final Map<int, List<int>> _departuresByWeekday;

  String get displayName => '$origin → $destination';

  /// Returns the published minute offsets for [weekday], where Monday is 1.
  ///
  /// A null result means no timetable has been published for that weekday; it
  /// is not a declaration that the route does not operate.
  List<int>? departuresFor(int weekday) {
    if (weekday < DateTime.monday || weekday > DateTime.sunday) {
      throw RangeError.range(weekday, DateTime.monday, DateTime.sunday);
    }
    return _departuresByWeekday[weekday];
  }
}

class WeishuiBusTimetable {
  const WeishuiBusTimetable._({required this.routes});

  final List<WeishuiBusRoute> routes;

  static Future<WeishuiBusTimetable> load({AssetBundle? bundle}) async {
    final raw = await (bundle ?? rootBundle).loadString(weishuiBusAssetPath);
    return parse(raw);
  }

  /// Parses the bundled JSON schema without guessing at malformed values.
  static WeishuiBusTimetable parse(String raw) {
    final root = _object(jsonDecode(raw), 'root');
    final version = root['schemaVersion'];
    if (version is! int || version != _schemaVersion) {
      _invalid('unsupported schemaVersion');
    }

    final rawRoutes = _array(root['routes'], 'routes');
    if (rawRoutes.isEmpty) _invalid('routes must not be empty');

    final routes = <WeishuiBusRoute>[];
    final routeIds = <String>{};
    for (var routeIndex = 0; routeIndex < rawRoutes.length; routeIndex++) {
      final path = 'routes[$routeIndex]';
      final route = _object(rawRoutes[routeIndex], path);
      final id = _nonEmptyText(route, 'id');
      if (!_routeIdPattern.hasMatch(id) || !routeIds.add(id)) {
        _invalid('$path.id must be unique lowercase text');
      }
      final origin = _nonEmptyText(route, 'from');
      final destination = _nonEmptyText(route, 'to');

      final rawServiceDays = _array(route['serviceDays'], '$path.serviceDays');
      if (rawServiceDays.isEmpty) {
        _invalid('$path.serviceDays must not be empty');
      }

      final serviceDays = <WeishuiBusServiceDay>[];
      final departuresByWeekday = <int, List<int>>{};
      for (
        var serviceIndex = 0;
        serviceIndex < rawServiceDays.length;
        serviceIndex++
      ) {
        final servicePath = '$path.serviceDays[$serviceIndex]';
        final service = _object(rawServiceDays[serviceIndex], servicePath);
        final rawWeekdays = _array(
          service['weekdays'],
          '$servicePath.weekdays',
        );
        if (rawWeekdays.isEmpty) {
          _invalid('$servicePath.weekdays must not be empty');
        }
        final rawDepartures = _array(
          service['departures'],
          '$servicePath.departures',
        );
        if (rawDepartures.isEmpty) {
          _invalid('$servicePath.departures must not be empty');
        }

        final departures = <int>[];
        var previous = -1;
        for (final value in rawDepartures) {
          if (value is! String) {
            _invalid('$servicePath.departures must contain HH:mm text');
          }
          final minutes = _parseMinutes(value);
          if (minutes <= previous) {
            _invalid('$servicePath.departures must be strictly increasing');
          }
          previous = minutes;
          departures.add(minutes);
        }
        final sharedDepartures = List<int>.unmodifiable(departures);

        final weekdays = <int>[];
        for (final value in rawWeekdays) {
          if (value is! int ||
              value < DateTime.monday ||
              value > DateTime.sunday) {
            _invalid('$servicePath.weekdays must contain values from 1 to 7');
          }
          if (departuresByWeekday.containsKey(value)) {
            _invalid('$servicePath.weekdays repeats weekday $value');
          }
          departuresByWeekday[value] = sharedDepartures;
          weekdays.add(value);
        }

        serviceDays.add(
          WeishuiBusServiceDay._(
            weekdays: List<int>.unmodifiable(weekdays),
            departures: sharedDepartures,
          ),
        );
      }

      routes.add(
        WeishuiBusRoute._(
          id: id,
          origin: origin,
          destination: destination,
          serviceDays: List<WeishuiBusServiceDay>.unmodifiable(serviceDays),
          departuresByWeekday: Map<int, List<int>>.unmodifiable(
            departuresByWeekday,
          ),
        ),
      );
    }

    return WeishuiBusTimetable._(
      routes: List<WeishuiBusRoute>.unmodifiable(routes),
    );
  }
}

/// Formats [minutes] since midnight as a zero-padded 24-hour wall-clock time.
String formatWeishuiBusTime(int minutes) {
  if (minutes < 0 || minutes >= Duration.minutesPerDay) {
    throw RangeError.range(minutes, 0, Duration.minutesPerDay - 1);
  }
  final hour = (minutes ~/ 60).toString().padLeft(2, '0');
  final minute = (minutes % 60).toString().padLeft(2, '0');
  return '$hour:$minute';
}
