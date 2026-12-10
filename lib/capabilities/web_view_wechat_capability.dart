import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../services/logging/logger.dart';
import '../services/host_platform.dart';
import 'qr_scanner_capability.dart';

/// Local implementation of WeChat QR scanning for trusted, visible WebViews.
class WebViewWeChatCapability {
  WebViewWeChatCapability.forEntryUrl(String url)
    : _origin = switch (Uri.tryParse(url)) {
        final Uri uri when uri.scheme == 'https' && uri.host.isNotEmpty =>
          uri.origin,
        _ => null,
      };

  static const _scanAction = 'mychu://wechat/scan';
  static const _scanObject = 'MyCHUWeChatScanner';
  static final _scanId = RegExp(r'^[0-9a-f]{32}$');
  static final _scanRequest = RegExp(
    r'^mychu://wechat/scan\?id=([0-9a-f]{32})$',
  );

  final String? _origin;
  bool _scanning = false;

  late final UserScript? script =
      _origin == null
          ? null
          : UserScript(
            source: '''
(() => {
  if (window !== window.top || location.origin !== ${jsonEncode(_origin)} ||
      window.WeixinJSBridge) return;

  let pending;
  let lastActivation = -Infinity;
  for (const type of ['click', 'keydown']) {
    addEventListener(type, (event) => {
      if (event.isTrusted) lastActivation = performance.now();
    }, true);
  }

  window.__mychuWeChatScan = {
    claim(id) {
      if (pending?.id !== id || pending.href !== location.href || pending.claimed) {
        return false;
      }
      pending.claimed = true;
      return true;
    },
    finish(id, text) {
      if (pending?.id !== id || !pending.claimed) return;
      const request = pending;
      pending = null;
      if (request.href !== location.href) return;
      request.complete(text === null
        ? {err_msg: 'scanQRCode:cancel'}
        : {err_msg: 'scanQRCode:ok', resultStr: text});
    },
  };

  function scan(options, complete) {
    if (options.scanType && !options.scanType.includes('qrCode')) {
      complete({err_msg: 'scanQRCode:fail unsupported scan type'});
      return;
    }
    if (performance.now() - lastActivation > 5000 ||
        navigator.userActivation?.isActive === false) {
      complete({err_msg: 'scanQRCode:fail user activation required'});
      return;
    }
    if (pending?.href === location.href) {
      complete({err_msg: 'scanQRCode:fail scan in progress'});
      return;
    }
    lastActivation = -Infinity;
    const id = Array.from(crypto.getRandomValues(new Uint8Array(16)),
      (byte) => byte.toString(16).padStart(2, '0')).join('');
    pending = {id, href: location.href, complete, claimed: false};
    const host = window.$_scanObject;
    if (host && typeof host.postMessage === 'function') {
      host.postMessage(id);
    } else {
      location.href = '$_scanAction?id=' + id;
    }
  }

  function checkResult(list = []) {
    return Object.fromEntries(list.map((name) => [name, name === 'scanQRCode']));
  }

  window.WeixinJSBridge = {
    invoke(name, options = {}, complete = () => {}) {
      if (name === 'scanQRCode') scan(options, complete);
      else if (name === 'checkJsApi') {
        complete({err_msg: 'checkJsApi:ok', checkResult: checkResult(options.jsApiList)});
      } else {
        complete({err_msg: name + ':fail not supported'});
      }
    },
    on() {},
  };

  // The upstream SDK waits for a WeChat user agent before completing config.
  // Report readiness for the local methods without changing the browser UA.
  function adaptWx(sdk) {
    sdk.ready = (callback) => callback();
    sdk.scanQRCode = (options = {}) => {
      scan(options, ({err_msg, ...result}) => {
        const response = {...result, errMsg: err_msg};
        if (err_msg === 'scanQRCode:ok') options.success?.(response);
        else if (err_msg === 'scanQRCode:cancel') options.cancel?.(response);
        else options.fail?.(response);
        options.complete?.(response);
      });
    };
    sdk.checkJsApi = (options = {}) => {
      const response = {errMsg: 'checkJsApi:ok', checkResult: checkResult(options.jsApiList)};
      options.success?.(response);
      options.complete?.(response);
    };
    return sdk;
  }

  let wx = adaptWx(window.wx ?? {config() {}, error() {}});
  Object.defineProperty(window, 'wx', {
    configurable: true,
    get: () => wx,
    set: (sdk) => { wx = sdk ? adaptWx(sdk) : wx; },
  });
  const dispatchReady = () => document.dispatchEvent(new Event('WeixinJSBridgeReady'));
  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', dispatchReady, {once: true});
  } else {
    queueMicrotask(dispatchReady);
  }
})();
''',
            injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
            forMainFrameOnly: true,
            allowedOriginRules: {_origin},
          );

  /// Registers a single native message on Android, scoped to the HTTPS
  /// document. Older WebView engines use the navigation fallback.
  Future<void> attach(
    BuildContext context,
    InAppWebViewController controller, {
    required bool Function() isActive,
  }) async {
    final origin = _origin;
    if (origin == null || HostPlatform.current != HostPlatform.android) {
      return;
    }
    try {
      if (!await WebViewFeature.isFeatureSupported(
            WebViewFeature.WEB_MESSAGE_LISTENER,
          ) ||
          !isActive()) {
        return;
      }
      await controller.addWebMessageListener(
        WebMessageListener(
          jsObjectName: _scanObject,
          allowedOriginRules: {origin},
          onPostMessage: (message, sourceOrigin, isMainFrame, _) {
            final id = message?.data;
            if (isMainFrame &&
                (sourceOrigin?.toString() == origin ||
                    sourceOrigin?.toString() == '$origin/') &&
                id is String &&
                _scanId.hasMatch(id) &&
                isActive()) {
              unawaited(_scan(context, controller, id, isActive));
            }
          },
        ),
      );
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: '网页扫码通道初始化失败');
    }
  }

  NavigationActionPolicy? handleNavigation(
    BuildContext context,
    InAppWebViewController controller,
    NavigationAction action, {
    required bool Function() isActive,
  }) {
    final url = action.request.url;
    if (url == null || url.scheme != 'mychu' || url.host != 'wechat') {
      return null;
    }
    final id = _scanRequest.firstMatch(url.toString())?.group(1);
    if (_origin != null && action.isForMainFrame && id != null && isActive()) {
      unawaited(_scan(context, controller, id, isActive));
    }
    return NavigationActionPolicy.CANCEL;
  }

  Future<void> _scan(
    BuildContext context,
    InAppWebViewController controller,
    String id,
    bool Function() isActive,
  ) async {
    final origin = jsonEncode(_origin);
    final requestId = jsonEncode(id);
    try {
      final claimed = await controller.evaluateJavascript(
        source:
            'location.origin === $origin && '
            'window.__mychuWeChatScan?.claim($requestId) === true',
      );
      if (claimed != true || !context.mounted || !isActive()) {
        if (kDebugMode && isActive()) AppLogger.info('网页扫码请求已失效');
        return;
      }

      final canScan = !_scanning && ModalRoute.of(context)?.isCurrent == true;
      if (kDebugMode) {
        AppLogger.info(canScan ? '网页扫码已调起' : '网页扫码页面当前不可用');
      }
      String? text;
      if (canScan) _scanning = true;
      try {
        if (canScan) {
          text = await qrScannerCapability.scan(
            context,
            QrScanRequest(
              decoder: (symbol) => QrDecodeResult.success(symbol.rawValue),
            ),
          );
        }
      } finally {
        if (canScan) _scanning = false;
        if (isActive()) {
          await controller.evaluateJavascript(
            source:
                'if (location.origin === $origin) '
                'window.__mychuWeChatScan?.finish($requestId, ${jsonEncode(text)});',
          );
        }
      }
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: '网页扫码失败');
      if (!context.mounted || !isActive()) return;
      ScaffoldMessenger.maybeOf(
        context,
      )?.showSnackBar(const SnackBar(content: Text('扫码暂时无法使用，请刷新页面后重试。')));
    }
  }
}
