import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

import 'package:html/dom.dart' as dom;

import 'mail_mime.dart';

/// 附件在正文里的展示信息。
class MailAttachmentLabel {
  final String name;
  final String size;

  const MailAttachmentLabel({required this.name, required this.size});
}

/// 邮件文档配色，浅色与深色模式均跟随应用主题。
class MailDocumentTheme {
  final Color textColor;
  final Color mutedColor;
  final Color linkColor;
  final Color surfaceColor;
  final Color borderColor;
  final Color accentColor;
  final Color onAccentColor;
  final Color avatarColor;
  final Color onAvatarColor;
  final bool isDark;

  const MailDocumentTheme({
    required this.textColor,
    required this.mutedColor,
    required this.linkColor,
    required this.surfaceColor,
    required this.borderColor,
    required this.accentColor,
    required this.onAccentColor,
    required this.avatarColor,
    required this.onAvatarColor,
    this.isDark = false,
  });
}

/// 把一封邮件组装成可直接交给 WebView 的完整 HTML 文档。
///
/// 输出是纯函数结果，不依赖 Flutter 运行时，便于离线测试。页面里不启用
/// 脚本：CSP 只放行 data URI 图片，远程图片要用户显式允许后才进入白名单，
/// 附件与邮件动作走 `mychu://` 自定义协议回到原生处理。
class MailHtmlDocument {
  const MailHtmlDocument._();

  /// 内嵌图片转 base64 后的总量上限，避免单封邮件把文档撑到几十兆。
  static const maxInlineImageBytes = 4 * 1024 * 1024;

  static const _textEscape = HtmlEscape(HtmlEscapeMode.element);

  static String build({
    required String subject,
    required String senderName,
    required String senderAddress,
    required String senderInitial,
    required String dateText,
    required String recipientsText,
    String ccText = '',
    required String bodyHtml,
    required String bodyText,
    required bool truncated,
    required bool allowRemoteImages,
    required bool showImageAction,
    required bool allowReplyAll,
    required List<MailAttachmentLabel> attachments,
    required Map<String, Uint8List> inlineImages,
    required MailDocumentTheme theme,
    required double availableWidth,
    bool forceLightBody = false,
  }) {
    final adaptDark = theme.isDark && !forceLightBody;
    final prepared = _prepareBody(
      bodyHtml,
      allowRemoteImages: allowRemoteImages,
      inlineImages: inlineImages,
      adaptDark: adaptDark,
      theme: theme,
    );
    final body = prepared.html;
    final content =
        body.isNotEmpty
            ? body
            : bodyText.trim().isEmpty
            ? '<p class="empty">这封邮件没有可显示的正文</p>'
            : '<div class="plain">${_textEscape.convert(bodyText.trim())}</div>';
    final imgSources = allowRemoteImages ? 'data: https: http:' : 'data:';
    final colorScheme = theme.isDark ? 'dark' : 'light';
    final lightBody = theme.isDark && forceLightBody && body.isNotEmpty;
    final sizing = _bodySizing(prepared.designWidth, availableWidth);

    return '''
<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="color-scheme" content="$colorScheme">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src $imgSources; style-src 'unsafe-inline'; font-src data:; script-src 'none'; form-action 'none'; base-uri 'none'">
<style>
:root { color-scheme: $colorScheme; }
html, body { margin: 0; padding: 0; background: transparent; }
body {
  font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "Helvetica Neue", "PingFang SC", "Microsoft YaHei", "Noto Sans SC", sans-serif;
  font-size: 15px;
  line-height: 1.6;
  color: ${_hex(theme.textColor)};
  overflow-wrap: break-word;
  -webkit-text-size-adjust: 100%;
  -webkit-tap-highlight-color: transparent;
}
main.sheet { padding: 10px 16px 32px; box-sizing: border-box; max-width: 100%; }
${lightBody ? '''
.body.body-light {
  background: #ffffff;
  color: #1f1f1f;
  color-scheme: light;
  border-radius: 12px;
  padding: 14px;
  box-sizing: border-box;
}
.body.body-light a { color: #0b57d0; }
.body.body-light blockquote { border-left-color: #dadce0; color: #5f6368; }
''' : ''}
.subject { font-size: 20px; font-weight: 700; line-height: 1.35; margin: 0 0 14px; }
.meta { display: flex; align-items: flex-start; gap: 12px; }
.avatar {
  flex: 0 0 auto;
  width: 40px;
  height: 40px;
  border-radius: 12px;
  background: ${_hex(theme.avatarColor)};
  color: ${_hex(theme.onAvatarColor)};
  font-size: 16px;
  font-weight: 700;
  display: flex;
  align-items: center;
  justify-content: center;
}
.who { flex: 1 1 auto; min-width: 0; }
.name { display: block; font-size: 14px; font-weight: 700; }
.addr { display: block; font-size: 12px; color: ${_hex(theme.mutedColor)}; overflow-wrap: anywhere; }
.date { flex: 0 0 auto; font-size: 12px; color: ${_hex(theme.mutedColor)}; white-space: nowrap; }
.meta-extra { margin-top: 10px; }
.to { font-size: 12px; color: ${_hex(theme.mutedColor)}; margin: 3px 0 0; line-height: 1.45; overflow-wrap: anywhere; }
hr { border: 0; border-top: 1px solid ${_hex(theme.borderColor)}; margin: 14px 0; }
/* 正文自成一块：越界内容裁在正文里，不会盖住页头与操作区。 */
.body {
  overflow-x: auto;
  overflow-y: hidden;
  overflow-wrap: break-word;
}
$sizing
.body img { max-width: 100% !important; height: auto !important; }
.body table { border-collapse: collapse; }
.body a { color: ${_hex(theme.linkColor)}; }
.body pre, .body code {
  font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;
  font-size: 13px;
  white-space: pre-wrap;
  word-break: break-word;
}
.body blockquote {
  margin: 0 0 8px;
  padding-left: 12px;
  border-left: 3px solid ${_hex(theme.borderColor)};
  color: ${_hex(theme.mutedColor)};
}
.plain { white-space: pre-wrap; }
.empty { color: ${_hex(theme.mutedColor)}; text-align: center; padding: 28px 0; }
.notice {
  font-size: 12px;
  color: ${_hex(theme.mutedColor)};
  background: ${_hex(theme.surfaceColor)};
  border-radius: 12px;
  padding: 10px 12px;
  margin: 0 0 12px;
}
.notice-action {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 12px;
}
.notice-link {
  flex: 0 0 auto;
  color: ${_hex(theme.accentColor)};
  font-weight: 600;
  text-decoration: none;
}
.mychu-blocked {
  display: inline-block;
  padding: 1px 6px;
  border: 1px solid ${_hex(theme.borderColor)};
  border-radius: 6px;
  background: ${_hex(theme.surfaceColor)};
  color: ${_hex(theme.mutedColor)};
  font-size: 11px;
}
.files { margin-top: 24px; }
.files h2 { font-size: 14px; font-weight: 700; margin: 0 0 8px; }
.file {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 12px;
  padding: 12px 14px;
  margin-bottom: 8px;
  border-radius: 14px;
  background: ${_hex(theme.surfaceColor)};
  color: ${_hex(theme.textColor)};
  text-decoration: none;
}
.file:active, .action:active, .notice-link:active { opacity: 0.72; }
.file-name { font-size: 14px; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.file-meta { flex: 0 0 auto; display: flex; align-items: center; gap: 6px; font-size: 12px; color: ${_hex(theme.mutedColor)}; }
.action {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  min-height: 40px;
  padding: 8px 20px;
  border-radius: 20px;
  background: ${_hex(theme.accentColor)};
  color: ${_hex(theme.onAccentColor)};
  font-size: 14px;
  font-weight: 600;
  text-decoration: none;
  box-sizing: border-box;
}
.action.secondary {
  border: 1px solid ${_hex(theme.borderColor)};
  background: transparent;
  color: ${_hex(theme.accentColor)};
  font-weight: 500;
}
.actions {
  display: flex;
  flex-wrap: wrap;
  gap: 8px;
  margin-top: 24px;
}
</style>
</head>
<body>
<main class="sheet">
<h1 class="subject">${_textEscape.convert(subject)}</h1>
<div class="meta">
  <div class="avatar">${_textEscape.convert(senderInitial)}</div>
  <div class="who">
    <span class="name">${_textEscape.convert(senderName)}</span>
    ${senderAddress.isEmpty ? '' : '<span class="addr">${_textEscape.convert(senderAddress)}</span>'}
  </div>
  <span class="date">${_textEscape.convert(dateText)}</span>
</div>
${(recipientsText.isEmpty && ccText.isEmpty) ? '' : '<div class="meta-extra">${recipientsText.isEmpty ? '' : '<p class="to">收件人：${_textEscape.convert(recipientsText)}</p>'}${ccText.isEmpty ? '' : '<p class="to">抄送：${_textEscape.convert(ccText)}</p>'}</div>'}
<hr>
${truncated ? '<p class="notice">内容较长，已截断显示</p>' : ''}
${showImageAction ? '<div class="notice notice-action"><span>已隐藏远程图片</span><a class="notice-link" href="mychu://show-images">显示图片</a></div>' : ''}
<section class="body${lightBody ? ' body-light' : ''}">$content</section>
${_attachments(attachments)}
<div class="actions">
<a class="action" href="mychu://reply">回复</a>
${allowReplyAll ? '<a class="action secondary" href="mychu://reply-all">回复全部</a>' : ''}
<a class="action secondary" href="mychu://forward">转发</a>
</div>
</main>
</body>
</html>
''';
  }

  static String _attachments(List<MailAttachmentLabel> attachments) {
    if (attachments.isEmpty) return '';
    final items = <String>[];
    for (var index = 0; index < attachments.length; index++) {
      final attachment = attachments[index];
      items.add(
        '<a class="file" href="mychu://attachment?index=$index">'
        '<span class="file-name">${_textEscape.convert(attachment.name)}</span>'
        '<span class="file-meta">${attachment.size.isEmpty ? '下载' : '${_textEscape.convert(attachment.size)} · 下载'}</span>'
        '</a>',
      );
    }
    return '<section class="files"><h2>附件（${attachments.length}）</h2>'
        '${items.join()}</section>';
  }

  /// 内嵌图片转 data URI；远程图片在未允许时换成占位文字，避免破图标。
  static ({String html, double? designWidth}) _prepareBody(
    String html, {
    required bool allowRemoteImages,
    required Map<String, Uint8List> inlineImages,
    required bool adaptDark,
    required MailDocumentTheme theme,
  }) {
    if (html.trim().isEmpty) return (html: '', designWidth: null);
    final container = dom.Element.tag('div')..innerHtml = html;
    var budget = maxInlineImageBytes;

    // 邮件自带的样式表作用于整个文档，会改到页头、附件与回复区。
    // 统一加上 `.body` 前缀，把它的影响范围收回到正文容器内。
    for (final style in container.querySelectorAll('style')) {
      final raw = adaptDark ? _adaptCssText(style.text, theme) : style.text;
      final scoped = _scopeCss(raw);
      style.nodes.clear();
      style.append(dom.Text(scoped));
    }

    if (adaptDark) {
      _adaptDarkElement(container, theme);
    }

    for (final image in container.querySelectorAll('img')) {
      final src = (image.attributes['src'] ?? '').trim();
      final alt = (image.attributes['alt'] ?? '').trim();
      String? placeholder;

      if (src.toLowerCase().startsWith('cid:')) {
        final bytes = inlineImages[normalizeMailCid(src)];
        if (bytes == null) {
          placeholder = alt.isEmpty ? '内嵌图片' : alt;
        } else if (bytes.length > budget) {
          placeholder = '图片过大';
        } else {
          budget -= bytes.length;
          image.attributes['src'] =
              'data:${imageMimeType(bytes)};base64,${base64Encode(bytes)}';
        }
      } else if (src.isEmpty) {
        placeholder = alt.isEmpty ? '图片' : alt;
      } else if (!allowRemoteImages) {
        if (_isTrackingPixel(image, alt)) {
          image.remove();
          continue;
        }
        placeholder = '图片已隐藏';
      }

      if (placeholder != null) {
        final span =
            dom.Element.tag('span')
              ..classes.add('mychu-blocked')
              ..text = placeholder;
        image.replaceWith(span);
      }
    }

    return (html: container.innerHtml, designWidth: _designWidth(container));
  }

  static bool _isTrackingPixel(dom.Element image, String alt) {
    if (alt.isNotEmpty) return false;
    bool isTiny(String? raw) {
      if (raw == null) return false;
      final value = raw.trim().toLowerCase();
      return value == '0' || value == '1' || value == '0px' || value == '1px';
    }

    if (isTiny(image.attributes['width']) ||
        isTiny(image.attributes['height'])) {
      return true;
    }
    final style = image.attributes['style'] ?? '';
    return RegExp(
      r'(?:^|[;\s])(width|height)\s*:\s*[01](?:px)?\b',
      caseSensitive: false,
    ).hasMatch(style);
  }

  /// 取邮件自身的设计宽度（常见 600/640/750），用于整体缩放而不是强行 reflow。
  static double? _designWidth(dom.Element container) {
    var widest = 0.0;
    for (final element in container.querySelectorAll('table, div, center')) {
      final attribute = element.attributes['width'];
      if (attribute != null) {
        widest = math.max(widest, _pixelWidth(attribute));
      }
      final style = element.attributes['style'];
      if (style != null) {
        for (final match in _cssWidthPattern.allMatches(style)) {
          widest = math.max(widest, double.tryParse(match.group(1)!) ?? 0);
        }
      }
    }
    for (final style in container.querySelectorAll('style')) {
      for (final match in _cssWidthPattern.allMatches(style.text)) {
        widest = math.max(widest, double.tryParse(match.group(1)!) ?? 0);
      }
    }
    if (widest < 480 || widest > 1200) return null;
    return widest;
  }

  static final _cssWidthPattern = RegExp(
    r'(?:^|[;{])\s*(?:max-)?width\s*:\s*(\d{3,4})px',
    caseSensitive: false,
  );

  static double _pixelWidth(String value) {
    final match = RegExp(r'^\s*(\d{3,4})\s*(?:px)?\s*$').firstMatch(value);
    if (match == null) return 0;
    return double.tryParse(match.group(1)!) ?? 0;
  }

  /// 宽度够就按原宽度排；不够就按原宽度排好后整体缩放，避免把邮件挤变形。
  static String _bodySizing(double? designWidth, double availableWidth) {
    if (designWidth == null || availableWidth <= 0) {
      return '.body { max-width: 100%; }';
    }
    final scale = (availableWidth / designWidth).clamp(0.5, 1.0);
    if (scale >= 0.999) return '.body { max-width: 100%; }';
    return '.body { width: ${designWidth.round()}px; '
        'zoom: ${scale.toStringAsFixed(3)}; }';
  }

  /// 给邮件样式表的每条选择器加上 `.body` 前缀。
  ///
  /// 邮件模板普遍写 `body{...}`、`*{...}`、`table{width:750px}` 这类全局规则，
  /// 不隔离就会把页头、附件行和回复按钮一起改掉，出现错位。
  static String _scopeCss(String rawCss) {
    final css = rawCss.replaceAll(RegExp(r'/\*[\s\S]*?\*/'), '');
    final output = StringBuffer();
    var index = 0;
    while (index < css.length) {
      final brace = css.indexOf('{', index);
      if (brace < 0) break;
      final semicolon = css.indexOf(';', index);
      if (semicolon >= 0 && semicolon < brace) {
        // 独立的 at 语句（@import、@charset 等）没有规则块，直接丢弃。
        index = semicolon + 1;
        continue;
      }
      final close = _matchingBrace(css, brace);
      if (close < 0) break;
      final prelude = css.substring(index, brace).trim();
      final block = css.substring(brace + 1, close);
      index = close + 1;
      if (prelude.isEmpty) continue;

      if (prelude.startsWith('@')) {
        final name = prelude.toLowerCase();
        if (name.startsWith('@media') ||
            name.startsWith('@supports') ||
            name.startsWith('@layer') ||
            name.startsWith('@container')) {
          final inner = _scopeCss(block);
          if (inner.trim().isNotEmpty) output.write('$prelude{$inner}');
        } else if (name.startsWith('@keyframes')) {
          output.write('$prelude{$block}');
        }
        // @font-face、@page 等与邮件排版无关，丢弃。
        continue;
      }

      final selectors = prelude
          .split(',')
          .map(_scopeSelector)
          .where((selector) => selector.isNotEmpty)
          .join(',');
      if (selectors.isEmpty) continue;
      output.write('$selectors{$block}');
    }
    return output.toString();
  }

  static String _scopeSelector(String selector) {
    var value = selector.trim();
    if (value.isEmpty) return '';
    // 去掉 html/body/:root 前缀，否则会生成永远匹配不到的嵌套选择器。
    while (true) {
      final stripped = value.replaceFirst(
        RegExp(r'^(html|body|:root)(\s+|$)', caseSensitive: false),
        '',
      );
      if (stripped == value) break;
      value = stripped.trim();
    }
    if (value.isEmpty) return '.body';
    if (RegExp(r'^\.body(?![\w-])').hasMatch(value)) return value;
    return '.body $value';
  }

  static int _matchingBrace(String css, int open) {
    var depth = 0;
    var quote = '';
    for (var index = open; index < css.length; index++) {
      final char = css[index];
      if (quote.isNotEmpty) {
        if (char == quote) quote = '';
        continue;
      }
      if (char == '"' || char == "'") {
        quote = char;
        continue;
      }
      if (char == '{') {
        depth++;
      } else if (char == '}') {
        depth--;
        if (depth == 0) return index;
      }
    }
    return -1;
  }

  /// 按文件头判断图片类型，data URI 缺少 MIME 时浏览器不会渲染。
  static String imageMimeType(Uint8List bytes) {
    if (bytes.length > 7 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47) {
      return 'image/png';
    }
    if (bytes.length > 2 && bytes[0] == 0xFF && bytes[1] == 0xD8) {
      return 'image/jpeg';
    }
    if (bytes.length > 3 &&
        bytes[0] == 0x47 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46) {
      return 'image/gif';
    }
    if (bytes.length > 11 &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x45 &&
        bytes[10] == 0x42 &&
        bytes[11] == 0x50) {
      return 'image/webp';
    }
    if (bytes.length > 1 && bytes[0] == 0x42 && bytes[1] == 0x4D) {
      return 'image/bmp';
    }
    return 'image/png';
  }

  static String _hex(Color color) {
    final value = color.toARGB32() & 0xFFFFFF;
    return '#${value.toRadixString(16).padLeft(6, '0')}';
  }

  static void _adaptDarkElement(dom.Element root, MailDocumentTheme theme) {
    for (final element in root.querySelectorAll('*')) {
      var keepMediumBg = false;
      final styleAttr = element.attributes['style'];
      if (styleAttr != null && styleAttr.trim().isNotEmpty) {
        final rewritten = _rewriteStyleDeclarations(styleAttr, theme);
        keepMediumBg = rewritten.keepMediumBackground;
        if (rewritten.css.isEmpty) {
          element.attributes.remove('style');
        } else {
          element.attributes['style'] = rewritten.css;
        }
      }

      final bgColorAttr = element.attributes['bgcolor'];
      if (bgColorAttr != null) {
        final parsed = _parseCssColor(bgColorAttr);
        if (parsed != null) {
          final adapted = _adaptDarkBackground(parsed, theme);
          if (adapted == 'transparent') {
            element.attributes.remove('bgcolor');
          } else if (adapted != null) {
            element.attributes['bgcolor'] = adapted;
          } else if (parsed.a >= 0.99 && _isMediumBright(parsed)) {
            keepMediumBg = true;
          }
        }
      }

      if (!keepMediumBg) {
        for (final attr in const ['color', 'text']) {
          final raw = element.attributes[attr];
          if (raw == null) continue;
          final parsed = _parseCssColor(raw);
          if (parsed == null) continue;
          final adapted = _adaptDarkForeground(parsed, theme);
          if (adapted != null) {
            element.attributes[attr] = adapted;
          }
        }
      }
    }
  }

  static String _adaptCssText(String rawCss, MailDocumentTheme theme) {
    final css = rawCss.replaceAll(RegExp(r'/\*[\s\S]*?\*/'), '');
    final output = StringBuffer();
    var index = 0;
    while (index < css.length) {
      final brace = css.indexOf('{', index);
      if (brace < 0) break;
      final semicolon = css.indexOf(';', index);
      if (semicolon >= 0 && semicolon < brace) {
        output.write(css.substring(index, semicolon + 1));
        index = semicolon + 1;
        continue;
      }
      final close = _matchingBrace(css, brace);
      if (close < 0) break;
      final prelude = css.substring(index, brace).trim();
      final block = css.substring(brace + 1, close);
      index = close + 1;
      if (prelude.isEmpty) continue;

      if (prelude.startsWith('@')) {
        final name = prelude.toLowerCase();
        if (name.startsWith('@media') ||
            name.startsWith('@supports') ||
            name.startsWith('@layer') ||
            name.startsWith('@container')) {
          output.write('$prelude{${_adaptCssText(block, theme)}}');
        } else {
          output.write('$prelude{$block}');
        }
        continue;
      }

      final rewritten = _rewriteStyleDeclarations(block, theme);
      output.write('$prelude{${rewritten.css}}');
    }
    return output.toString();
  }

  static ({String css, bool keepMediumBackground}) _rewriteStyleDeclarations(
    String rawBlock,
    MailDocumentTheme theme,
  ) {
    final declarations = _splitDeclarations(rawBlock);
    final entries =
        <({String prop, String value, bool important})>[];
    var keepMediumBackground = false;

    for (final raw in declarations) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) continue;
      final colon = trimmed.indexOf(':');
      if (colon <= 0) {
        entries.add((prop: trimmed, value: '', important: false));
        continue;
      }
      final prop = trimmed.substring(0, colon).trim().toLowerCase();
      var value = trimmed.substring(colon + 1).trim();
      var important = false;
      final importantMatch = RegExp(
        r'\s*!\s*important\s*$',
        caseSensitive: false,
      ).firstMatch(value);
      if (importantMatch != null) {
        important = true;
        value = value.substring(0, importantMatch.start).trim();
      }
      if (prop == 'background-color' || prop == 'background') {
        final result = _rewriteBackgroundValue(
          value,
          theme,
          shorthand: prop == 'background',
        );
        value = result.value;
        if (result.keepMediumBackground) {
          keepMediumBackground = true;
        }
      }
      entries.add((prop: prop, value: value, important: important));
    }

    final out = <String>[];
    for (final entry in entries) {
      if (entry.value.isEmpty && !entry.prop.contains(':')) {
        if (entry.prop.isNotEmpty) out.add(entry.prop);
        continue;
      }
      var value = entry.value;
      if (entry.prop == 'color' && !keepMediumBackground) {
        final parsed = _parseCssColor(value);
        if (parsed != null) {
          value = _adaptDarkForeground(parsed, theme) ?? value;
        }
      } else if (entry.prop == 'border-color' ||
          RegExp(r'^border-(top|right|bottom|left)-color$').hasMatch(
            entry.prop,
          )) {
        final adapted = _rewriteBorderColors(value, theme);
        if (adapted != null) value = adapted;
      } else if (entry.prop == 'border' ||
          RegExp(r'^border-(top|right|bottom|left)$').hasMatch(entry.prop)) {
        final adapted = _rewriteBorderColors(value, theme);
        if (adapted != null) value = adapted;
      }
      final suffix = entry.important ? ' !important' : '';
      out.add('${entry.prop}:$value$suffix');
    }

    return (
      css: out.join(';'),
      keepMediumBackground: keepMediumBackground,
    );
  }

  static ({String value, bool keepMediumBackground}) _rewriteBackgroundValue(
    String value,
    MailDocumentTheme theme, {
    required bool shorthand,
  }) {
    final lower = value.toLowerCase();
    if (lower.contains('url(') || lower.contains('gradient(')) {
      return (value: value, keepMediumBackground: false);
    }
    if (!shorthand) {
      final parsed = _parseCssColor(value);
      if (parsed == null) return (value: value, keepMediumBackground: false);
      final adapted = _adaptDarkBackground(parsed, theme);
      if (adapted != null) {
        return (value: adapted, keepMediumBackground: false);
      }
      return (
        value: value,
        keepMediumBackground: parsed.a >= 0.99 && _isMediumBright(parsed),
      );
    }

    final tokens = _splitCssTokens(value);
    var changed = false;
    var keepMedium = false;
    final nextTokens = <String>[];
    for (final token in tokens) {
      final parsed = _parseCssColor(token);
      if (parsed != null && token.trim().toLowerCase() != 'transparent') {
        final adapted = _adaptDarkBackground(parsed, theme);
        if (adapted != null) {
          changed = true;
          nextTokens.add(adapted);
          continue;
        }
        if (parsed.a >= 0.99 && _isMediumBright(parsed)) {
          keepMedium = true;
        }
      }
      nextTokens.add(token);
    }
    return (
      value: changed ? nextTokens.join(' ') : value,
      keepMediumBackground: keepMedium,
    );
  }

  static String? _rewriteBorderColors(String value, MailDocumentTheme theme) {
    final tokens = _splitCssTokens(value);
    var changed = false;
    final nextTokens = <String>[];
    for (final token in tokens) {
      final parsed = _parseCssColor(token);
      if (parsed != null) {
        final adapted = _adaptDarkBorderColor(parsed, theme);
        if (adapted != null) {
          changed = true;
          nextTokens.add(adapted);
          continue;
        }
      }
      nextTokens.add(token);
    }
    return changed ? nextTokens.join(' ') : null;
  }

  static List<String> _splitDeclarations(String raw) {
    final result = <String>[];
    var depth = 0;
    var quote = '';
    var start = 0;
    for (var i = 0; i < raw.length; i++) {
      final ch = raw[i];
      if (quote.isNotEmpty) {
        if (ch == quote) quote = '';
        continue;
      }
      if (ch == '"' || ch == "'") {
        quote = ch;
        continue;
      }
      if (ch == '(') {
        depth++;
      } else if (ch == ')') {
        if (depth > 0) depth--;
      } else if (ch == ';' && depth == 0) {
        result.add(raw.substring(start, i));
        start = i + 1;
      }
    }
    if (start < raw.length) {
      result.add(raw.substring(start));
    }
    return result;
  }

  static List<String> _splitCssTokens(String value) {
    final tokens = <String>[];
    var depth = 0;
    var start = -1;
    for (var i = 0; i < value.length; i++) {
      final ch = value[i];
      if (ch == '(') {
        depth++;
        start = start < 0 ? i : start;
      } else if (ch == ')') {
        if (depth > 0) depth--;
        start = start < 0 ? i : start;
      } else if (depth == 0 && ch.trim().isEmpty) {
        if (start >= 0) {
          tokens.add(value.substring(start, i));
          start = -1;
        }
      } else {
        start = start < 0 ? i : start;
      }
    }
    if (start >= 0) {
      tokens.add(value.substring(start));
    }
    return tokens;
  }

  static bool _isMediumBright(Color color) {
    final lum = color.computeLuminance();
    return lum >= 0.25 && lum < 0.45;
  }

  static String? _adaptDarkForeground(Color color, MailDocumentTheme theme) {
    if (color.a == 0 || color.computeLuminance() >= 0.30) return null;
    final hsl = _toHsl(color);
    if (hsl.s <= 0.16) {
      final target = hsl.l <= 0.28 ? theme.textColor : theme.mutedColor;
      return _formatColor(target, alpha: color.a);
    }
    final nextL = (0.76 - hsl.l * 0.20).clamp(0.62, 0.78);
    final nextS = hsl.s.clamp(0.35, 0.85);
    var lifted = _fromHsl(hsl.h, nextS, nextL);
    if (lifted.computeLuminance() < 0.32) {
      lifted = _fromHsl(hsl.h, nextS, 0.74);
    }
    return _formatColor(lifted, alpha: color.a);
  }

  static String? _adaptDarkBackground(Color color, MailDocumentTheme theme) {
    if (color.a < 0.08 || color.computeLuminance() < 0.45) return null;
    final hsl = _toHsl(color);
    if (hsl.s <= 0.14) {
      if (hsl.l >= 0.97) return 'transparent';
      return _formatColor(theme.surfaceColor, alpha: color.a);
    }
    final nextL = (1.0 - hsl.l).clamp(0.16, 0.26);
    final nextS = (hsl.s * 0.55).clamp(0.15, 0.55);
    return _formatColor(_fromHsl(hsl.h, nextS, nextL), alpha: color.a);
  }

  static String? _adaptDarkBorderColor(Color color, MailDocumentTheme theme) {
    if (color.a == 0) return null;
    final hsl = _toHsl(color);
    if (hsl.s <= 0.15 && (hsl.l <= 0.25 || hsl.l >= 0.75)) {
      return _formatColor(theme.borderColor, alpha: color.a);
    }
    return null;
  }

  static String _formatColor(Color color, {double? alpha}) {
    final a = (alpha ?? color.a).clamp(0.0, 1.0);
    if (a >= 0.999) return _hex(color);
    final r = (color.r * 255).round().clamp(0, 255);
    final g = (color.g * 255).round().clamp(0, 255);
    final b = (color.b * 255).round().clamp(0, 255);
    return 'rgba($r, $g, $b, ${a.toStringAsFixed(2)})';
  }

  static ({double h, double s, double l}) _toHsl(Color color) {
    final r = color.r;
    final g = color.g;
    final b = color.b;
    final max = math.max(r, math.max(g, b));
    final min = math.min(r, math.min(g, b));
    final l = (max + min) / 2;
    if (max == min) return (h: 0, s: 0, l: l);
    final d = max - min;
    final s = l > 0.5 ? d / (2 - max - min) : d / (max + min);
    double h;
    if (max == r) {
      h = (g - b) / d + (g < b ? 6 : 0);
    } else if (max == g) {
      h = (b - r) / d + 2;
    } else {
      h = (r - g) / d + 4;
    }
    return (h: h / 6, s: s, l: l);
  }

  static Color _fromHsl(double h, double s, double l) {
    if (s == 0) {
      final v = (l * 255).round().clamp(0, 255);
      return Color.fromARGB(255, v, v, v);
    }
    double hueToRgb(double p, double q, double t) {
      var x = t;
      if (x < 0) x += 1;
      if (x > 1) x -= 1;
      if (x < 1 / 6) return p + (q - p) * 6 * x;
      if (x < 1 / 2) return q;
      if (x < 2 / 3) return p + (q - p) * (2 / 3 - x) * 6;
      return p;
    }

    final q = l < 0.5 ? l * (1 + s) : l + s - l * s;
    final p = 2 * l - q;
    final r = (hueToRgb(p, q, h + 1 / 3) * 255).round().clamp(0, 255);
    final g = (hueToRgb(p, q, h) * 255).round().clamp(0, 255);
    final b = (hueToRgb(p, q, h - 1 / 3) * 255).round().clamp(0, 255);
    return Color.fromARGB(255, r, g, b);
  }

  static Color? _parseCssColor(String raw) {
    final text = raw.trim().toLowerCase();
    if (text.isEmpty) return null;

    if (text.startsWith('#')) {
      final hex = text.substring(1);
      if (!RegExp(r'^[0-9a-f]+$').hasMatch(hex)) return null;
      if (hex.length == 3 || hex.length == 4) {
        final r = int.parse(hex[0] * 2, radix: 16);
        final g = int.parse(hex[1] * 2, radix: 16);
        final b = int.parse(hex[2] * 2, radix: 16);
        final a = hex.length == 4 ? int.parse(hex[3] * 2, radix: 16) : 255;
        return Color.fromARGB(a, r, g, b);
      }
      if (hex.length == 6 || hex.length == 8) {
        final r = int.parse(hex.substring(0, 2), radix: 16);
        final g = int.parse(hex.substring(2, 4), radix: 16);
        final b = int.parse(hex.substring(4, 6), radix: 16);
        final a = hex.length == 8 ? int.parse(hex.substring(6, 8), radix: 16) : 255;
        return Color.fromARGB(a, r, g, b);
      }
      return null;
    }

    final rgbMatch = RegExp(
      r'^rgba?\(\s*([^)]+)\s*\)$',
    ).firstMatch(text);
    if (rgbMatch != null) {
      return _parseRgbBody(rgbMatch.group(1)!);
    }

    return _namedCssColors[text];
  }

  static Color? _parseRgbBody(String body) {
    var normalized = body.trim();
    String? alphaPart;
    final slash = normalized.indexOf('/');
    if (slash >= 0) {
      alphaPart = normalized.substring(slash + 1).trim();
      normalized = normalized.substring(0, slash).trim();
    }
    final parts =
        normalized.contains(',')
            ? normalized.split(',').map((item) => item.trim()).toList()
            : normalized.split(RegExp(r'\s+')).where((s) => s.isNotEmpty).toList();
    if (parts.length < 3 || parts.length > 4) return null;
    if (parts.length == 4) alphaPart ??= parts[3];

    final r = _parseChannel(parts[0]);
    final g = _parseChannel(parts[1]);
    final b = _parseChannel(parts[2]);
    if (r == null || g == null || b == null) return null;
    final a = alphaPart == null ? 255 : _parseAlpha(alphaPart);
    if (a == null) return null;
    return Color.fromARGB(a, r, g, b);
  }

  static int? _parseChannel(String raw) {
    final text = raw.trim();
    if (text.endsWith('%')) {
      final pct = double.tryParse(text.substring(0, text.length - 1).trim());
      if (pct == null) return null;
      return ((pct / 100) * 255).round().clamp(0, 255);
    }
    final numVal = double.tryParse(text);
    if (numVal == null) return null;
    return numVal.round().clamp(0, 255);
  }

  static int? _parseAlpha(String raw) {
    final text = raw.trim();
    if (text.endsWith('%')) {
      final pct = double.tryParse(text.substring(0, text.length - 1).trim());
      if (pct == null) return null;
      return ((pct / 100) * 255).round().clamp(0, 255);
    }
    final val = double.tryParse(text);
    if (val == null) return null;
    return (val * 255).round().clamp(0, 255);
  }

  static const _namedCssColors = <String, Color>{
    'transparent': Color(0x00000000),
    'black': Color(0xFF000000),
    'windowtext': Color(0xFF000000),
    'white': Color(0xFFFFFFFF),
    'gray': Color(0xFF808080),
    'grey': Color(0xFF808080),
    'silver': Color(0xFFC0C0C0),
    'whitesmoke': Color(0xFFF5F5F5),
    'gainsboro': Color(0xFFDCDCDC),
    'lightgray': Color(0xFFD3D3D3),
    'lightgrey': Color(0xFFD3D3D3),
    'darkgray': Color(0xFFA9A9A9),
    'darkgrey': Color(0xFFA9A9A9),
    'dimgray': Color(0xFF696969),
    'dimgrey': Color(0xFF696969),
    'red': Color(0xFFFF0000),
    'darkred': Color(0xFF8B0000),
    'maroon': Color(0xFF800000),
    'crimson': Color(0xFFDC143C),
    'blue': Color(0xFF0000FF),
    'darkblue': Color(0xFF00008B),
    'navy': Color(0xFF000080),
    'mediumblue': Color(0xFF0000CD),
    'royalblue': Color(0xFF4169E1),
    'green': Color(0xFF008000),
    'darkgreen': Color(0xFF006400),
    'forestgreen': Color(0xFF228B22),
    'purple': Color(0xFF800080),
    'indigo': Color(0xFF4B0082),
    'teal': Color(0xFF008080),
    'darkcyan': Color(0xFF008B8B),
    'brown': Color(0xFFA52A2A),
    'saddlebrown': Color(0xFF8B4513),
    'sienna': Color(0xFFA0522D),
    'olive': Color(0xFF808000),
    'orange': Color(0xFFFFA500),
    'darkorange': Color(0xFFFF8C00),
    'gold': Color(0xFFFFD700),
    'yellow': Color(0xFFFFFF00),
    'cyan': Color(0xFF00FFFF),
    'aqua': Color(0xFF00FFFF),
    'magenta': Color(0xFFFF00FF),
    'fuchsia': Color(0xFFFF00FF),
    'aliceblue': Color(0xFFF0F8FF),
    'antiquewhite': Color(0xFFFAEBD7),
    'azure': Color(0xFFF0FFFF),
    'beige': Color(0xFFF5F5DC),
    'bisque': Color(0xFFFFE4C4),
    'blanchedalmond': Color(0xFFFFEBCD),
    'cornsilk': Color(0xFFFFF8DC),
    'floralwhite': Color(0xFFFFFAF0),
    'ghostwhite': Color(0xFFF8F8FF),
    'honeydew': Color(0xFFF0FFF0),
    'ivory': Color(0xFFFFFFF0),
    'lavender': Color(0xFFE6E6FA),
    'lavenderblush': Color(0xFFFFF0F5),
    'lemonchiffon': Color(0xFFFFFACD),
    'linen': Color(0xFFFAF0E6),
    'mintcream': Color(0xFFF5FFFA),
    'mistyrose': Color(0xFFFFE4E1),
    'moccasin': Color(0xFFFFE4B5),
    'oldlace': Color(0xFFFDF5E6),
    'papayawhip': Color(0xFFFFEFD5),
    'peachpuff': Color(0xFFFFDAB9),
    'seashell': Color(0xFFFFF5EE),
    'snow': Color(0xFFFFFAFA),
    'wheat': Color(0xFFF5DEB3),
    'lightyellow': Color(0xFFFFFFE0),
    'lightcyan': Color(0xFFE0FFFF),
    'lightblue': Color(0xFFADD8E6),
    'lightgreen': Color(0xFF90EE90),
    'lightpink': Color(0xFFFFB6C1),
    'pink': Color(0xFFFFC0CB),
    'tan': Color(0xFFD2B48C),
  };
}
