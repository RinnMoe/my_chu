import 'dart:convert';
import 'dart:ui';

import 'package:seasonal_decor/seasonal_decor.dart';

class SeasonalDecorCampaign {
  const SeasonalDecorCampaign({
    required this.id,
    required this.startsAt,
    required this.endsAt,
    required this.greeting,
    required this.animation,
  });

  final String id;
  final DateTime startsAt;
  final DateTime endsAt;
  final String? greeting;
  final SeasonalDecorAnimation? animation;

  bool isActiveAt(DateTime now) =>
      !now.isBefore(startsAt) && now.isBefore(endsAt);

  static SeasonalDecorCampaign? tryParse(Object? value) {
    try {
      final row = _object(value);
      final id = row['id'];
      final startsAt = _date(row['starts_at']);
      final endsAt = _date(row['ends_at']);
      if (row['schema_version'] != 1 ||
          id is! String ||
          !_uuid.hasMatch(id) ||
          !endsAt.isAfter(startsAt)) {
        return null;
      }
      final text = row['greeting'];
      String? greeting;
      if (text != null) {
        if (text is! String ||
            text.trim().isEmpty ||
            text.runes.length > 24 ||
            _control.hasMatch(text)) {
          return null;
        }
        greeting = text.trim();
      }
      final appearance = row['appearance'];
      final playDuration = row['play_duration_ms'];
      if ((appearance == null) != (playDuration == null)) return null;
      final animation =
          appearance == null
              ? null
              : SeasonalDecorAnimation._parse(
                appearance,
                Duration(milliseconds: _integer(playDuration, 1000, 60000)),
              );
      if (greeting == null && animation == null) return null;
      return SeasonalDecorCampaign(
        id: id,
        startsAt: startsAt,
        endsAt: endsAt,
        greeting: greeting,
        animation: animation,
      );
    } on FormatException {
      return null;
    } on JsonUnsupportedObjectError {
      return null;
    }
  }
}

class SeasonalDecorAnimation {
  SeasonalDecorAnimation({
    required DecorConfig config,
    required this.opacity,
    required this.duration,
  }) : preset = SeasonalPreset.custom(config);

  final SeasonalPreset preset;
  DecorConfig get config => preset.baseConfig;
  final double opacity;
  final Duration duration;

  static SeasonalDecorAnimation _parse(Object value, Duration duration) {
    final appearance = _object(value);
    if (utf8.encode(jsonEncode(appearance)).length > 16384) _invalid();
    final styles = _list(appearance['styles'], 8).map(_particle).toList();
    final backdrops = _list(appearance['backdrops'], 4).map(_backdrop).toList();
    final count = _integer(appearance['particleCount'], 0, 120);
    final fireworks = appearance['fireworks'];
    final fire = fireworks == null ? null : _object(fireworks);
    final spawnRate = _number(appearance['spawnRate'], 0, 120);
    if ((count == 0) != styles.isEmpty ||
        (fire != null && count < 2) ||
        (count > 0 && fire == null && spawnRate == 0) ||
        (count == 0 && backdrops.isEmpty)) {
      _invalid();
    }
    if (fire != null) {
      _ordered(fire, const [
        ('sparksPerBurstMin', 'sparksPerBurstMax'),
        ('rocketMinSpeed', 'rocketMaxSpeed'),
        ('rocketLifeMin', 'rocketLifeMax'),
        ('sparkMinSpeed', 'sparkMaxSpeed'),
        ('sparkLifeMin', 'sparkLifeMax'),
        ('sparkMinSize', 'sparkMaxSize'),
      ]);
    }
    return SeasonalDecorAnimation(
      duration: duration,
      opacity: _number(appearance['opacity'], 0.01, 1),
      config: DecorConfig(
        particleCount: count,
        speedMultiplier: _number(appearance['speedMultiplier'], 0.1, 2),
        spawnRate: spawnRate,
        spawnRateScale: 1,
        drift: _number(appearance['drift'], 0, 120),
        flow: _enum(ParticleFlow.values, appearance['flow']),
        wrapMode: _enum(DecorWrapMode.values, appearance['wrapMode']),
        styles: List.unmodifiable(styles),
        backdrops: List.unmodifiable(backdrops),
        enableFireworks: fire != null,
        rocketsMax: fire == null ? 0 : _integer(fire['rocketsMax'], 1, 4),
        rocketSpawnRate:
            fire == null ? 0 : _number(fire['rocketSpawnRate'], 0.1, 4),
        sparksPerBurstMin:
            fire == null ? 0 : _integer(fire['sparksPerBurstMin'], 1, 40),
        sparksPerBurstMax:
            fire == null ? 0 : _integer(fire['sparksPerBurstMax'], 1, 40),
        burstHeightFactor:
            fire == null ? 0 : _number(fire['burstHeightFactor'], 0, 1),
        gravityY: fire == null ? 0 : _number(fire['gravityY'], 0, 300),
        rocketMinSpeed:
            fire == null ? 0 : _number(fire['rocketMinSpeed'], 1, 600),
        rocketMaxSpeed:
            fire == null ? 0 : _number(fire['rocketMaxSpeed'], 1, 600),
        rocketLifeMin:
            fire == null ? 0 : _number(fire['rocketLifeMin'], 0.1, 3),
        rocketLifeMax:
            fire == null ? 0 : _number(fire['rocketLifeMax'], 0.1, 3),
        rocketSize: fire == null ? 0 : _number(fire['rocketSize'], 1, 12),
        rocketDrift: fire == null ? 0 : _number(fire['rocketDrift'], 0, 120),
        sparkMinSpeed:
            fire == null ? 0 : _number(fire['sparkMinSpeed'], 0, 400),
        sparkMaxSpeed:
            fire == null ? 0 : _number(fire['sparkMaxSpeed'], 0, 400),
        sparkLifeMin: fire == null ? 0 : _number(fire['sparkLifeMin'], 0.1, 3),
        sparkLifeMax: fire == null ? 0 : _number(fire['sparkLifeMax'], 0.1, 3),
        sparkMinSize: fire == null ? 0 : _number(fire['sparkMinSize'], 1, 24),
        sparkMaxSize: fire == null ? 0 : _number(fire['sparkMaxSize'], 1, 24),
      ),
    );
  }
}

final _uuid = RegExp(r'^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$');
final _control = RegExp(r'[\x00-\x1f\x7f-\x9f\u2028\u2029]');
final _colorFormat = RegExp(r'^#[0-9a-fA-F]{6}$');
final _timeZone = RegExp(r'(?:Z|[+-]\d{2}:?\d{2})$');

Never _invalid() => throw const FormatException('Invalid seasonal decor');

Map<String, dynamic> _object(Object? value) =>
    value is Map<String, dynamic> ? value : _invalid();

List<dynamic> _list(Object? value, int max) =>
    value is List && value.length <= max ? value : _invalid();

double _number(Object? value, num min, num max) =>
    value is num && value.isFinite && value >= min && value <= max
        ? value.toDouble()
        : _invalid();

int _integer(Object? value, int min, int max) =>
    value is int && value >= min && value <= max ? value : _invalid();

T _enum<T extends Enum>(List<T> values, Object? value) {
  for (final entry in values) {
    if (entry.name == value) return entry;
  }
  return _invalid();
}

DateTime _date(Object? value) {
  if (value is! String || !_timeZone.hasMatch(value)) return _invalid();
  return DateTime.tryParse(value)?.toUtc() ?? _invalid();
}

Color _color(Object? value) =>
    value is String && _colorFormat.hasMatch(value)
        ? Color(0xff000000 | int.parse(value.substring(1), radix: 16))
        : _invalid();

void _ordered(Map<String, dynamic> values, List<(String, String)> pairs) {
  for (final (first, last) in pairs) {
    final min = values[first];
    final max = values[last];
    if (min is! num || max is! num || min > max) _invalid();
  }
}

ParticleStyle _particle(Object? value) {
  final style = _object(value);
  _ordered(style, const [
    ('minSize', 'maxSize'),
    ('minSpeed', 'maxSpeed'),
    ('minRotationSpeed', 'maxRotationSpeed'),
  ]);
  return ParticleStyle(
    shape: _enum(ParticleShape.values, style['shape']),
    color: _color(style['color']),
    opacity: _number(style['opacity'], 0.01, 1),
    minSize: _number(style['minSize'], 1, 36),
    maxSize: _number(style['maxSize'], 1, 36),
    minSpeed: _number(style['minSpeed'], 0, 400),
    maxSpeed: _number(style['maxSpeed'], 0, 400),
    minRotationSpeed: _number(style['minRotationSpeed'], -8, 8),
    maxRotationSpeed: _number(style['maxRotationSpeed'], -8, 8),
  );
}

DecorBackdrop _backdrop(Object? value) {
  final layer = _object(value);
  return DecorBackdrop(
    type: _enum(BackdropType.values, layer['type']),
    layer: _enum(BackdropLayer.values, layer['layer']),
    color: _color(layer['color']),
    opacity: _number(layer['opacity'], 0.01, 1),
    anchor: Offset(_number(layer['x'], 0, 1), _number(layer['y'], 0, 1)),
    sizeFactor: _number(layer['sizeFactor'], 0.01, 0.6),
  );
}
