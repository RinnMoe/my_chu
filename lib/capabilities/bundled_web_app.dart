import 'package:flutter_inappwebview/flutter_inappwebview.dart';

/// Only documents compiled into this APK can acquire a host channel.
/// Different domains isolate cookies, DOM storage and WebMessage listeners.
enum BundledWebApp {
  yui(
    'feature.ai.assistant',
    'appassets.androidplatform.net',
    'chat_demo',
    'MyCHUBridge',
    'index.html',
  ),
  wrapped(
    'feature.yearly.report',
    'wrapped.mychu.invalid',
    'yearly_report',
    'MyCHUYearlyBridge',
    'wrapped-2026.html',
  );

  const BundledWebApp(
    this.featureId,
    this.domain,
    this.directory,
    this.channel,
    this.document,
  );
  final String featureId, domain, directory, channel, document;
  String get origin => 'https://$domain';
  String get path => '/assets/flutter_assets/assets/$directory/$document';
  String get url => '$origin$path';

  bool allows(String target) {
    final uri = Uri.tryParse(target);
    return uri != null &&
        uri.scheme == 'https' &&
        uri.authority == domain &&
        uri.path == path;
  }

  bool trusts(WebUri? source, bool mainFrame) =>
      mainFrame &&
      (source?.toString() == origin || source?.toString() == '$origin/');

  InAppWebViewSettings settings() => InAppWebViewSettings(
    javaScriptEnabled: true,
    domStorageEnabled: this == yui,
    databaseEnabled: this == yui,
    allowFileAccess: false,
    allowContentAccess: false,
    allowFileAccessFromFileURLs: false,
    allowUniversalAccessFromFileURLs: false,
    mixedContentMode: MixedContentMode.MIXED_CONTENT_NEVER_ALLOW,
    transparentBackground: true,
    supportMultipleWindows: false,
    javaScriptCanOpenWindowsAutomatically: false,
    thirdPartyCookiesEnabled: false,
    mediaPlaybackRequiresUserGesture: true,
    useOnDownloadStart: this == yui,
    useOnRenderProcessGone: true,
    useShouldOverrideUrlLoading: true,
    webViewAssetLoader: WebViewAssetLoader(
      domain: domain,
      pathHandlers: [AssetsPathHandler(path: '/assets/')],
    ),
  );

  Future<WebMessageListener> attach(
    InAppWebViewController controller,
    void Function(WebMessage?, WebUri?, bool, dynamic) receive,
  ) async {
    final listener = WebMessageListener(
      jsObjectName: channel,
      allowedOriginRules: {origin},
      onPostMessage: (message, source, mainFrame, reply) {
        if (trusts(source, mainFrame)) {
          receive(message, source, mainFrame, reply);
        }
      },
    );
    try {
      await controller.addWebMessageListener(listener);
      return listener;
    } catch (_) {
      listener.dispose();
      rethrow;
    }
  }
}
