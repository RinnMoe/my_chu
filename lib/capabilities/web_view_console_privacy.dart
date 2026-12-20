import 'dart:collection';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';

/// Shared console-silencing script for built-in WebViews.
///
/// The page itself is still responsible for not exposing sensitive values in
/// trusted native code. This script only prevents page scripts from flooding
/// the host console through the WebView bridge.
class WebViewConsolePrivacy {
  const WebViewConsolePrivacy._();

  static final UserScript script = UserScript(
    source: r'''
(() => {
  const discard = () => undefined;
  for (const name of ['log', 'info', 'debug', 'warn', 'error']) {
    try {
      Object.defineProperty(console, name, {
        configurable: false,
        enumerable: false,
        writable: false,
        value: discard,
      });
    } catch (_) {
      try { console[name] = discard; } catch (_) {}
    }
  }
})();
''',
    injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
    forMainFrameOnly: false,
  );

  static final UnmodifiableListView<UserScript> scripts =
      UnmodifiableListView<UserScript>([script]);
}
