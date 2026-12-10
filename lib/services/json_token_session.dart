import 'dart:convert';
import 'dart:io';

import 'federated_session.dart';
import 'logging/logger.dart';
import 'scoped_cookie_jar.dart';
import 'service_endpoints.dart';

class JsonTokenSessionResult {
  const JsonTokenSessionResult({
    this.token,
    this.expiresAt,
    this.cookieHeader = '',
    this.authExpired = false,
    this.cookieEvents = const [],
  });

  final String? token;
  final DateTime? expiresAt;
  final String cookieHeader;
  final bool authExpired;
  final List<FederatedSetCookieEvent> cookieEvents;
}

/// Host-only cookie-to-token exchange. It never submits a password or invokes
/// the SPA's logout endpoint while preparing an existing identity session.
class JsonTokenSession {
  static Future<JsonTokenSessionResult> acquire(
    CampusServiceDefinition definition,
    TokenFromJson policy,
    String rootCookies, {
    String serviceCookies = '',
  }) async {
    if (!definition.allowsUri(policy.tokenUri) ||
        policy.tokenUri.scheme != definition.seedUri.scheme) {
      throw StateError('令牌端点不属于声明的服务范围');
    }
    if (serviceCookies.isNotEmpty) {
      final jar = ScopedCookieJar()..seed(policy.tokenUri, serviceCookies);
      final cached = await _readToken(policy, jar);
      if (cached.result.token != null || !cached.rejected) {
        return cached.result;
      }
    }
    final exchange = await FederatedSession.exchange(
      startUri: definition.startUri,
      identityCookieHeader: rootCookies,
      label: definition.id.value,
      definition: definition,
    );
    if (exchange.endedAtIdentityLogin) {
      return const JsonTokenSessionResult(authExpired: true);
    }
    return (await _readToken(
      policy,
      exchange.jar,
      cookieEvents: exchange.cookieEvents,
    )).result;
  }

  static Future<({JsonTokenSessionResult result, bool rejected})> _readToken(
    TokenFromJson policy,
    ScopedCookieJar jar, {
    List<FederatedSetCookieEvent> cookieEvents = const [],
  }) async {
    const empty = JsonTokenSessionResult();
    final cookies = jar.headerFor(policy.tokenUri);
    if (cookies.isEmpty) return (result: empty, rejected: true);
    final client =
        HttpClient()..connectionTimeout = FederatedSession.connectionTimeout;
    try {
      final request = await client
          .getUrl(policy.tokenUri)
          .timeout(FederatedSession.connectionTimeout);
      request.followRedirects = false;
      request.headers.set(HttpHeaders.cookieHeader, cookies);
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      final response = await request.close().timeout(
        FederatedSession.requestTimeout,
      );
      jar.collect(policy.tokenUri, response);
      final setCookies = response.headers[HttpHeaders.setCookieHeader];
      final location = response.headers.value(HttpHeaders.locationHeader);
      final identityRedirect =
          location != null &&
          FederatedSession.isIdentityLoginUri(
            policy.tokenUri.resolve(location),
          );
      final bytes = await response
          .fold<List<int>>([], (all, part) {
            if (all.length + part.length > 1024 * 1024) {
              throw const FormatException('认证响应过大');
            }
            return all..addAll(part);
          })
          .timeout(FederatedSession.requestTimeout);
      if (identityRedirect) {
        // A service redirect is retried through the declared authorization
        // entry; only that exchange may classify the root identity as expired.
        return (result: empty, rejected: true);
      }
      if (response.statusCode != HttpStatus.ok) {
        return (
          result: empty,
          rejected:
              response.statusCode == HttpStatus.unauthorized ||
              response.statusCode == HttpStatus.forbidden,
        );
      }
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is! Map) return (result: empty, rejected: false);
      final status = decoded['status'];
      if (status != null && status != 200 && status != '200') {
        return (
          result: empty,
          rejected:
              status == 401 ||
              status == '401' ||
              status == 403 ||
              status == '403',
        );
      }
      final token = _at(decoded, policy.tokenPath);
      final seconds = int.tryParse('${_at(decoded, policy.expiresInPath)}');
      if (token is! String ||
          token.isEmpty ||
          token.length > 8192 ||
          seconds == null ||
          seconds <= 0) {
        return (result: empty, rejected: false);
      }
      return (
        result: JsonTokenSessionResult(
          token: token,
          expiresAt: DateTime.now().toUtc().add(Duration(seconds: seconds)),
          cookieHeader: jar.headerFor(policy.tokenUri),
          cookieEvents: [
            ...cookieEvents,
            if (setCookies != null && setCookies.isNotEmpty)
              FederatedSetCookieEvent(
                requestUri: policy.tokenUri,
                values: setCookies,
              ),
          ],
        ),
        rejected: false,
      );
    } catch (error, stackTrace) {
      // Transport and malformed responses remain local service failures. They
      // must not trigger a root login or expose raw responses in diagnostics.
      AppLogger.error(
        error is FormatException ? const FormatException('认证响应格式异常') : error,
        stackTrace: stackTrace,
        context: '课堂实录获取令牌失败',
      );
      return (result: empty, rejected: false);
    } finally {
      client.close(force: true);
    }
  }

  static Object? _at(Object? value, List<String> path) {
    for (final key in path) {
      if (value is! Map) return null;
      value = value[key];
    }
    return value;
  }
}
