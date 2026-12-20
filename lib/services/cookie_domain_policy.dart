/// Shared pure domain/path/header rules for HTTP cookies.
///
/// Campus session jars and federated third-party jars keep separate storage,
/// account scopes and credential policies, but must not maintain divergent
/// cookie matching semantics. This class owns only the stateless RFC rules.
class CookieDomainPolicy {
  const CookieDomainPolicy._();

  static bool domainAttributeMatches(String sourceHost, String domain) {
    final source = sourceHost.toLowerCase();
    final normalized = domain.toLowerCase();
    return source == normalized || source.endsWith('.$normalized');
  }

  static bool domainMatches({
    required String host,
    required String domain,
    required bool hostOnly,
  }) {
    final normalizedHost = host.toLowerCase();
    final normalizedDomain = domain.toLowerCase();
    if (hostOnly) return normalizedHost == normalizedDomain;
    return domainAttributeMatches(normalizedHost, normalizedDomain);
  }

  static bool pathMatches(String requestPath, String cookiePath) {
    if (cookiePath == '/') return true;
    if (requestPath == cookiePath) return true;
    if (!requestPath.startsWith(cookiePath)) return false;
    return cookiePath.endsWith('/') ||
        (requestPath.length > cookiePath.length &&
            requestPath[cookiePath.length] == '/');
  }

  static String defaultPath(Uri uri) {
    final path = uri.path;
    if (path.isEmpty || path == '/' || !path.contains('/')) return '/';
    final lastSlash = path.lastIndexOf('/');
    return lastSlash == 0 ? '/' : path.substring(0, lastSlash);
  }

  static Map<String, String> parseCookieHeader(String header) {
    final result = <String, String>{};
    for (final part in header.split(';')) {
      final separator = part.indexOf('=');
      if (separator <= 0) continue;
      final name = part.substring(0, separator).trim();
      if (name.isEmpty) continue;
      result[name] = part.substring(separator + 1).trim();
    }
    return result;
  }
}
