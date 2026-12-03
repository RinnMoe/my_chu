import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';

/// 导出的会话归档文件名称与二进制内容。
class ChatDemoExportResult {
  const ChatDemoExportResult({required this.fileName, required this.bytes});

  final String fileName;
  final Uint8List bytes;
}

/// 导出的 ZIP 归档超过宿主大小限制。
class ChatDemoExportTooLargeException implements Exception {}

/// 通过同源 clear.html / export.html 读写 chat-demo 的 IndexedDB、localStorage 和缓存。
///
/// 使用独立的 Headless WebView，因此可以从原生设置页调用，不需要 AI 页面
/// 保持打开；不会读取或修改 API Key。
abstract final class ChatDemoStorageService {
  static const _origin = 'https://appassets.androidplatform.net';
  static const _clearUrl =
      '$_origin/assets/flutter_assets/assets/chat_demo/clear.html';
  static const _exportUrl =
      '$_origin/assets/flutter_assets/assets/chat_demo/export.html';

  /// 解析前端导出结果（{ empty, name, base64, error }）；无会话时返回 null。
  static ChatDemoExportResult? parseExportPayload(Object? value) {
    if (value is! Map) {
      throw StateError('Chat export returned unexpected payload: $value');
    }
    final error = value['error'];
    if (error is String && error.isNotEmpty) {
      if (error == 'file_too_large') {
        throw ChatDemoExportTooLargeException();
      }
      throw StateError('Chat export failed: $error');
    }
    if (value['empty'] == true) {
      return null;
    }
    final name = value['name'];
    final encoded = value['base64'];
    if (name is! String ||
        name.trim().isEmpty ||
        encoded is! String ||
        encoded.isEmpty) {
      throw StateError('Chat export returned incomplete archive metadata');
    }
    return ChatDemoExportResult(
      fileName: name.split(RegExp(r'[/\\]')).last,
      bytes: Uint8List.fromList(base64Decode(encoded)),
    );
  }

  static Future<ChatDemoExportResult?> exportHistory() async {
    if (!Platform.isAndroid) {
      throw UnsupportedError('Chat history export is Android-only');
    }

    final completer = Completer<ChatDemoExportResult?>();
    var settled = false;
    HeadlessInAppWebView? webView;

    void completeError(Object error) {
      if (!settled) {
        settled = true;
        completer.completeError(error);
      }
    }

    webView = HeadlessInAppWebView(
      initialUrlRequest: URLRequest(url: WebUri(_exportUrl)),
      initialSettings: InAppWebViewSettings(
        javaScriptEnabled: true,
        domStorageEnabled: true,
        databaseEnabled: true,
        webViewAssetLoader: WebViewAssetLoader(
          domain: 'appassets.androidplatform.net',
          pathHandlers: [AssetsPathHandler(path: '/assets/')],
        ),
      ),
      onLoadStop: (controller, url) async {
        if (settled) return;
        try {
          final result = await controller.callAsyncJavaScript(
            functionBody: 'return await window.exportMyChuChatDemo?.();',
          );
          if (result?.error != null) {
            completeError(
              StateError('Chat export failed: ${result?.error}'),
            );
            return;
          }
          final parsed = parseExportPayload(result?.value);
          if (!settled) {
            settled = true;
            completer.complete(parsed);
          }
        } on Object catch (diagnosticError) {
          completeError(diagnosticError);
        }
      },
      onReceivedError: (controller, request, error) {
        if (request.isForMainFrame == true) {
          completeError(
            StateError(
              'Chat storage export page failed: ${error.description}',
            ),
          );
        }
      },
    );

    try {
      await webView.run();
      return await completer.future.timeout(const Duration(seconds: 30));
    } finally {
      try {
        await webView.dispose();
      } on Object {
        // Headless WebView may already be torn down by a page failure.
      }
    }
  }

  static Future<void> clearHistory() async {
    if (!Platform.isAndroid) {
      throw UnsupportedError('Chat history clearing is Android-only');
    }

    final completer = Completer<void>();
    var settled = false;
    HeadlessInAppWebView? webView;

    void completeError(Object error) {
      if (!settled) {
        settled = true;
        completer.completeError(error);
      }
    }

    webView = HeadlessInAppWebView(
      initialUrlRequest: URLRequest(url: WebUri(_clearUrl)),
      initialSettings: InAppWebViewSettings(
        javaScriptEnabled: true,
        domStorageEnabled: true,
        databaseEnabled: true,
        webViewAssetLoader: WebViewAssetLoader(
          domain: 'appassets.androidplatform.net',
          pathHandlers: [AssetsPathHandler(path: '/assets/')],
        ),
      ),
      onLoadStop: (controller, url) async {
        if (settled) return;
        try {
          final result = await controller.callAsyncJavaScript(
            functionBody: 'return await window.clearMyChuChatDemo();',
          );
          final value = result?.value;
          if (value is Map && value['database'] == 'deleted') {
            settled = true;
            completer.complete();
          } else {
            completeError(
              StateError(
                'Chat storage cleanup failed: ${result?.error ?? value}',
              ),
            );
          }
        } on Object catch (diagnosticError) {
          completeError(diagnosticError);
        }
      },
      onReceivedError: (controller, request, error) {
        if (request.isForMainFrame == true) {
          completeError(
            StateError(
              'Chat storage cleanup page failed: ${error.description}',
            ),
          );
        }
      },
    );

    try {
      await webView.run();
      await completer.future.timeout(const Duration(seconds: 12));
    } finally {
      try {
        await webView.dispose();
      } on Object {
        // Headless WebView may already be torn down by a page failure.
      }
    }
  }
}
