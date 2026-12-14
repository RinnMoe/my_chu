import 'dart:convert';

/// A developer or contributor entry loaded from `assets/data/developers.json`.
class DeveloperPerson {
  const DeveloperPerson({
    this.name,
    required this.github,
    this.githubId,
    this.email,
  });

  factory DeveloperPerson.fromJson(
    Object? raw, {
    required String context,
  }) {
    if (raw is! Map) {
      throw FormatException('$context must be a JSON object.');
    }
    const allowedKeys = {'name', 'github', 'githubId', 'email'};
    for (final key in raw.keys) {
      if (key is! String || !allowedKeys.contains(key)) {
        throw FormatException('$context contains unsupported key "$key".');
      }
    }

    final rawGithub = raw['github'];
    if (rawGithub is! String) {
      throw FormatException('$context.github must be a string.');
    }
    final github = rawGithub.trim();
    if (!_githubUsernamePattern.hasMatch(github)) {
      throw FormatException(
        '$context.github "$github" is not a valid GitHub username.',
      );
    }

    final rawName = raw['name'];
    String? name;
    if (rawName != null) {
      if (rawName is! String || rawName.trim().isEmpty) {
        throw FormatException('$context.name must be a non-empty string.');
      }
      name = rawName.trim();
    }

    final rawGithubId = raw['githubId'];
    int? githubId;
    if (rawGithubId != null) {
      if (rawGithubId is! int || rawGithubId <= 0) {
        throw FormatException(
          '$context.githubId must be a positive integer.',
        );
      }
      githubId = rawGithubId;
    }

    final rawEmail = raw['email'];
    String? email;
    if (rawEmail != null) {
      if (rawEmail is! String) {
        throw FormatException('$context.email must be a string.');
      }
      final trimmedEmail = rawEmail.trim();
      if (!_emailPattern.hasMatch(trimmedEmail)) {
        throw FormatException(
          '$context.email "$trimmedEmail" is not a valid email address.',
        );
      }
      email = trimmedEmail;
    }

    return DeveloperPerson(
      name: name,
      github: github,
      githubId: githubId,
      email: email,
    );
  }

  static final RegExp _githubUsernamePattern = RegExp(
    r'^[A-Za-z0-9](?:[A-Za-z0-9-]{0,37}[A-Za-z0-9])?$',
  );
  static final RegExp _emailPattern = RegExp(r'^[^\s@]+@[^\s@]+\.[^\s@]+$');

  final String? name;
  final String github;
  final int? githubId;
  final String? email;

  /// Display name shown in the UI: explicit [name] or fallback to [github].
  String get displayName {
    final trimmed = name?.trim();
    if (trimmed != null && trimmed.isNotEmpty) {
      return trimmed;
    }
    return github;
  }

  /// Canonical GitHub profile URL.
  String get profileUrl => 'https://github.com/$github';

  /// GitHub avatar URL using numeric user ID when known, otherwise username PNG.
  String get avatarUrl => githubId != null
      ? 'https://avatars.githubusercontent.com/u/$githubId?s=128'
      : 'https://github.com/$github.png?size=128';

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is DeveloperPerson &&
          name == other.name &&
          github == other.github &&
          githubId == other.githubId &&
          email == other.email;

  @override
  int get hashCode => Object.hash(name, github, githubId, email);
}

/// Authoritative catalog of developers and contributors bundled from
/// `assets/data/developers.json`.
class DevelopersCatalog {
  const DevelopersCatalog({
    required this.developers,
    required this.contributors,
  });

  const DevelopersCatalog.empty()
      : developers = const <DeveloperPerson>[],
        contributors = const <DeveloperPerson>[];

  factory DevelopersCatalog.parseJson(String raw) {
    final decoded = jsonDecode(raw);
    return DevelopersCatalog.fromJson(decoded);
  }

  factory DevelopersCatalog.fromJson(Object? raw) {
    if (raw is! Map) {
      throw const FormatException('Developers catalog root must be an object.');
    }
    const allowedKeys = {'developers', 'contributors'};
    for (final key in raw.keys) {
      if (key is! String || !allowedKeys.contains(key)) {
        throw FormatException(
          'Developers catalog contains unsupported key "$key".',
        );
      }
    }
    if (!raw.containsKey('developers') || !raw.containsKey('contributors')) {
      throw const FormatException(
        'Developers catalog must define both "developers" and "contributors".',
      );
    }

    final developers = _parsePersonList(
      raw['developers'],
      fieldName: 'developers',
      requireNonEmpty: true,
    );
    final contributors = _parsePersonList(
      raw['contributors'],
      fieldName: 'contributors',
      requireNonEmpty: false,
    );

    return DevelopersCatalog(
      developers: List.unmodifiable(developers),
      contributors: List.unmodifiable(contributors),
    );
  }

  static const String assetPath = 'assets/data/developers.json';

  final List<DeveloperPerson> developers;
  final List<DeveloperPerson> contributors;

  static List<DeveloperPerson> _parsePersonList(
    Object? rawList, {
    required String fieldName,
    required bool requireNonEmpty,
  }) {
    if (rawList is! List) {
      throw FormatException('"$fieldName" must be a JSON array.');
    }
    if (requireNonEmpty && rawList.isEmpty) {
      throw FormatException('"$fieldName" must contain at least one entry.');
    }
    final seenUsernames = <String>{};
    final result = <DeveloperPerson>[];
    for (var index = 0; index < rawList.length; index++) {
      final person = DeveloperPerson.fromJson(
        rawList[index],
        context: '$fieldName[$index]',
      );
      final normalized = person.github.toLowerCase();
      if (!seenUsernames.add(normalized)) {
        throw FormatException(
          'Duplicate GitHub username "${person.github}" in "$fieldName".',
        );
      }
      result.add(person);
    }
    return result;
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is DevelopersCatalog &&
          _listEquals(developers, other.developers) &&
          _listEquals(contributors, other.contributors);

  @override
  int get hashCode =>
      Object.hash(Object.hashAll(developers), Object.hashAll(contributors));

  static bool _listEquals<T>(List<T> a, List<T> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}
