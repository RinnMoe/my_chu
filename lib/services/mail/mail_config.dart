/// 校园邮箱账号配置（不含密码）。
///
/// 密码由 `MailCredentialStore` 单独写入安全存储，配置对象可以安全地出现在
/// 设置页状态与 SharedPreferences 中。
library;

enum MailSecurity { ssl, starttls }

/// 已经校方 SMTP 验证的别名信封策略。未配置策略时只允许账号地址发信。
enum MailAliasEnvelope { account, alias }

String mailAddressKey(String value) => value.trim().toLowerCase();

class MailAccountConfig {
  static const chdDomain = 'chd.edu.cn';
  static const defaultImapHost = 'imaphz.qiye.163.com';
  static const defaultImapPort = 993;

  /// 网易企业邮箱杭州节点的发件服务器，与收件主机遵循同一命名规则。
  static const defaultSmtpHost = 'smtphz.qiye.163.com';
  static const defaultSmtpPort = 465;

  static const _emailPattern = r'^[^@\s]+@[^@\s]+\.[^@\s]+$';
  static final _emailRegExp = RegExp(_emailPattern);

  static final _aliasLocalPart = RegExp(
    r"^[A-Za-z0-9!#$%&'*+/=?^_`{|}~-]+(?:\.[A-Za-z0-9!#$%&'*+/=?^_`{|}~-]+)*$",
  );

  final String email;
  final String? aliasEmail;
  final bool preferAlias;
  final String imapHost;
  final int imapPort;
  final MailSecurity imapSecurity;
  final String smtpHost;
  final int smtpPort;
  final MailSecurity smtpSecurity;

  const MailAccountConfig({
    required this.email,
    this.aliasEmail,
    this.preferAlias = false,
    required this.imapHost,
    required this.imapPort,
    this.imapSecurity = MailSecurity.ssl,
    required this.smtpHost,
    required this.smtpPort,
    this.smtpSecurity = MailSecurity.ssl,
  });

  factory MailAccountConfig.chd(String email) {
    return MailAccountConfig(
      email: email.trim(),
      imapHost: defaultImapHost,
      imapPort: defaultImapPort,
      imapSecurity: MailSecurity.ssl,
      smtpHost: defaultSmtpHost,
      smtpPort: defaultSmtpPort,
      smtpSecurity: MailSecurity.ssl,
    );
  }

  static int defaultPortFor(MailSecurity security) =>
      security == MailSecurity.ssl ? 993 : 143;

  static int defaultSmtpPortFor(MailSecurity security) =>
      security == MailSecurity.ssl ? 465 : 587;

  /// 发件主机默认沿用收件主机的命名规则：`imaphz` → `smtphz`、`imap.` → `smtp.`。
  ///
  /// 自建服务器通常收发同主机，此时原样返回。
  static String deriveSmtpHost(String imapHost) {
    final host = imapHost.trim().toLowerCase();
    if (host.startsWith('imap')) return 'smtp${host.substring(4)}';
    return host;
  }

  /// 校园邮箱地址固定使用校园域名，界面只需收集前缀。
  static String emailFromPrefix(String raw) {
    final prefix = prefixOf(raw);
    return prefix.isEmpty ? '' : '$prefix@$chdDomain';
  }

  /// 取出 `@` 之前的前缀，完整地址与纯前缀都接受。
  static String prefixOf(String? raw) {
    final value = (raw ?? '').trim();
    if (value.isEmpty) return '';
    final at = value.indexOf('@');
    final prefix = at < 0 ? value : value.substring(0, at);
    return prefix.replaceAll(RegExp(r'\s+'), '');
  }

  bool get usesCampusSmtp =>
      mailAddressKey(email).endsWith('@$chdDomain') &&
      mailAddressKey(smtpHost) == defaultSmtpHost &&
      smtpPort == defaultSmtpPort &&
      smtpSecurity == MailSecurity.ssl;

  String? aliasFromPrefix(String input) {
    if (input.contains(RegExp(r'[\x00-\x1F\x7F]'))) return null;
    final local = input.trim();
    if (local.length > 64 || !_aliasLocalPart.hasMatch(local)) return null;
    final address = '$local@$chdDomain';
    return mailAddressKey(address) == mailAddressKey(email) ? null : address;
  }

  String? _parseStoredAlias(String input) {
    if (input.contains(RegExp(r'[\x00-\x1F\x7F]'))) return null;
    final trimmed = input.trim();
    const suffix = '@$chdDomain';
    if (!trimmed.toLowerCase().endsWith(suffix)) return null;
    return aliasFromPrefix(
      trimmed.substring(0, trimmed.length - suffix.length),
    );
  }

  String? get validAlias =>
      aliasEmail == null ? null : _parseStoredAlias(aliasEmail!);

  MailAccountConfig withAlias(String? alias, {bool preferAlias = false}) {
    return MailAccountConfig(
      email: email,
      aliasEmail: alias,
      preferAlias: alias != null && preferAlias,
      imapHost: imapHost,
      imapPort: imapPort,
      imapSecurity: imapSecurity,
      smtpHost: smtpHost,
      smtpPort: smtpPort,
      smtpSecurity: smtpSecurity,
    );
  }

  String? get validationError {
    final normalizedEmail = email.trim();
    if (!_emailRegExp.hasMatch(normalizedEmail)) {
      return '请输入完整的邮箱地址';
    }
    final imapError = _hostError(imapHost, '请填写收件服务器地址');
    if (imapError != null) return imapError;
    if (imapPort < 1 || imapPort > 65535) {
      return '端口需在 1 到 65535 之间';
    }
    final smtpError = _hostError(smtpHost, '请填写发件服务器地址');
    if (smtpError != null) return smtpError;
    if (smtpPort < 1 || smtpPort > 65535) {
      return '端口需在 1 到 65535 之间';
    }
    return null;
  }

  bool get isValid => validationError == null;

  static String? _hostError(String value, String emptyMessage) {
    final host = value.trim();
    if (host.isEmpty) return emptyMessage;
    if (host.contains('/') || host.contains(':')) {
      return '服务器地址不要包含协议或端口';
    }
    return null;
  }

  MailAccountConfig copyWith({
    String? email,
    String? imapHost,
    int? imapPort,
    MailSecurity? imapSecurity,
    String? smtpHost,
    int? smtpPort,
    MailSecurity? smtpSecurity,
  }) {
    return MailAccountConfig(
      email: email ?? this.email,
      aliasEmail: email == null || email == this.email ? aliasEmail : null,
      preferAlias: (email == null || email == this.email) && preferAlias,
      imapHost: imapHost ?? this.imapHost,
      imapPort: imapPort ?? this.imapPort,
      imapSecurity: imapSecurity ?? this.imapSecurity,
      smtpHost: smtpHost ?? this.smtpHost,
      smtpPort: smtpPort ?? this.smtpPort,
      smtpSecurity: smtpSecurity ?? this.smtpSecurity,
    );
  }

  /// 载荷 schema 2 增加发件服务器字段；键名与凭证作用域保持不变。
  Map<String, dynamic> toJson() => {
    'schema': 2,
    'email': email,
    if (validAlias case final alias?) 'aliasEmail': alias,
    if (validAlias != null && preferAlias) 'preferAlias': true,
    'imapHost': imapHost,
    'imapPort': imapPort,
    'imapSecurity': imapSecurity.name,
    'smtpHost': smtpHost,
    'smtpPort': smtpPort,
    'smtpSecurity': smtpSecurity.name,
  };

  /// 兼容 schema 1：缺少或非法的发件字段按收件主机推导。
  static MailAccountConfig? fromJson(Map<String, dynamic> json) {
    final email = (json['email'] ?? '').toString().trim();
    final imapHost = (json['imapHost'] ?? '').toString().trim();
    final imapPort = _intFrom(json['imapPort']);
    if (email.isEmpty || imapHost.isEmpty || imapPort == null) return null;

    final imapSecurity = _securityFrom(json['imapSecurity']);
    final rawSmtpHost = (json['smtpHost'] ?? '').toString().trim();
    var smtpHost =
        rawSmtpHost.isEmpty ? deriveSmtpHost(imapHost) : rawSmtpHost;
    if (_hostError(smtpHost, '') != null) {
      smtpHost = deriveSmtpHost(imapHost);
    }
    final smtpSecurity = _securityFrom(json['smtpSecurity']);
    final rawSmtpPort = _intFrom(json['smtpPort']);
    final smtpPort =
        rawSmtpPort == null || rawSmtpPort < 1 || rawSmtpPort > 65535
            ? defaultSmtpPortFor(smtpSecurity)
            : rawSmtpPort;

    final config = MailAccountConfig(
      email: email,
      imapHost: imapHost,
      imapPort: imapPort,
      imapSecurity: imapSecurity,
      smtpHost: smtpHost,
      smtpPort: smtpPort,
      smtpSecurity: smtpSecurity,
    );
    if (!config.isValid) return null;
    final rawAlias = json['aliasEmail'];
    final alias = rawAlias is String ? config._parseStoredAlias(rawAlias) : null;
    return config.withAlias(alias, preferAlias: json['preferAlias'] == true);
  }

  static MailSecurity _securityFrom(Object? value) =>
      MailSecurity.values.firstWhere(
        (item) => item.name == value,
        orElse: () => MailSecurity.ssl,
      );

  static int? _intFrom(Object? value) => switch (value) {
    final int number => number,
    final String text => int.tryParse(text),
    _ => null,
  };

  @override
  bool operator ==(Object other) {
    return other is MailAccountConfig &&
        other.email == email &&
        other.aliasEmail == aliasEmail &&
        other.preferAlias == preferAlias &&
        other.imapHost == imapHost &&
        other.imapPort == imapPort &&
        other.imapSecurity == imapSecurity &&
        other.smtpHost == smtpHost &&
        other.smtpPort == smtpPort &&
        other.smtpSecurity == smtpSecurity;
  }

  @override
  int get hashCode => Object.hash(
    email,
    aliasEmail,
    preferAlias,
    imapHost,
    imapPort,
    imapSecurity,
    smtpHost,
    smtpPort,
    smtpSecurity,
  );
}
