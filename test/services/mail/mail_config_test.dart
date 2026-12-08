import 'package:flutter_test/flutter_test.dart';
import 'package:mychu/services/mail/mail_config.dart';

MailAccountConfig chdConfig({String email = '20221234@chd.edu.cn'}) =>
    MailAccountConfig.chd(email);

void main() {
  group('prefixOf 与 emailFromPrefix', () {
    test('纯前缀、完整地址与含空白都归一到前缀', () {
      expect(MailAccountConfig.prefixOf('20221234'), '20221234');
      expect(MailAccountConfig.prefixOf('20221234@chd.edu.cn'), '20221234');
      expect(MailAccountConfig.prefixOf(' 20221234 '), '20221234');
      expect(MailAccountConfig.prefixOf('2022 1234'), '20221234');
      expect(MailAccountConfig.prefixOf('20221234 @chd.edu.cn'), '20221234');
    });

    test('空输入与 null 都返回空串', () {
      expect(MailAccountConfig.prefixOf(null), '');
      expect(MailAccountConfig.prefixOf('   '), '');
      expect(MailAccountConfig.emailFromPrefix(''), '');
    });

    test('前缀补全为校园域名地址', () {
      expect(
        MailAccountConfig.emailFromPrefix('20221234'),
        '20221234@chd.edu.cn',
      );
    });
  });

  group('deriveSmtpHost', () {
    test('按 imaphz 与 imap. 前缀推导发件主机', () {
      expect(
        MailAccountConfig.deriveSmtpHost('imaphz.qiye.163.com'),
        'smtphz.qiye.163.com',
      );
      expect(
        MailAccountConfig.deriveSmtpHost('imap.example.com'),
        'smtp.example.com',
      );
    });

    test('收发同主机时原样返回，并归一大小写与空白', () {
      expect(MailAccountConfig.deriveSmtpHost('mail.example.com'),
          'mail.example.com');
      expect(
        MailAccountConfig.deriveSmtpHost(' IMAPHZ.QIYE.163.COM '),
        'smtphz.qiye.163.com',
      );
    });
  });

  group('默认端口', () {
    test('IMAP 与 SMTP 按加密方式给出默认端口', () {
      expect(MailAccountConfig.defaultPortFor(MailSecurity.ssl), 993);
      expect(MailAccountConfig.defaultPortFor(MailSecurity.starttls), 143);
      expect(MailAccountConfig.defaultSmtpPortFor(MailSecurity.ssl), 465);
      expect(MailAccountConfig.defaultSmtpPortFor(MailSecurity.starttls), 587);
    });

    test('校园配置使用网易杭州节点并判定为校内 SMTP', () {
      final config = chdConfig();
      expect(config.imapHost, 'imaphz.qiye.163.com');
      expect(config.imapPort, 993);
      expect(config.smtpHost, 'smtphz.qiye.163.com');
      expect(config.smtpPort, 465);
      expect(config.usesCampusSmtp, isTrue);
      expect(config.isValid, isTrue);
    });
  });

  group('aliasFromPrefix', () {
    test('生成别名地址，别名与账号同名时拒绝', () {
      final config = chdConfig();
      expect(config.aliasFromPrefix('teacher'), 'teacher@chd.edu.cn');
      expect(config.aliasFromPrefix('a.b'), 'a.b@chd.edu.cn');
      expect(config.aliasFromPrefix('20221234'), isNull);
      expect(config.aliasFromPrefix('20221234@chd.edu.cn'), isNull);
    });

    test('别名大小写不同也视为同一地址', () {
      expect(chdConfig().aliasFromPrefix('20221234'.toUpperCase()), isNull);
    });

    test('空白本地名、超长与非法字符都拒绝', () {
      final config = chdConfig();
      expect(config.aliasFromPrefix(''), isNull);
      expect(config.aliasFromPrefix('a b'), isNull);
      expect(config.aliasFromPrefix('a@b'), isNull);
      expect(config.aliasFromPrefix('a' * 64), isNotNull);
      expect(config.aliasFromPrefix('a' * 65), isNull);
    });

    test('含控制字符的输入拒绝', () {
      expect(chdConfig().aliasFromPrefix('a\u0000b'), isNull);
      expect(chdConfig().aliasFromPrefix('a\u007fb'), isNull);
    });
  });

  group('validAlias', () {
    test('只接受校园域名的别名，跨域名地址视为无效', () {
      final config = chdConfig().withAlias('teacher@chd.edu.cn');
      expect(config.validAlias, 'teacher@chd.edu.cn');
      final foreign = chdConfig().withAlias('teacher@example.com');
      expect(foreign.validAlias, isNull);
    });

    test('别名等于账号地址时视为无效', () {
      final config = chdConfig().withAlias('20221234@chd.edu.cn');
      expect(config.validAlias, isNull);
    });
  });

  group('withAlias 与 copyWith 的别名失效规则', () {
    // 调用方传入的是 aliasFromPrefix 的结果（完整地址或 null），withAlias 自身不校验。
    test('preferAlias 只在存在有效别名时保留', () {
      final config = chdConfig();
      final valid = config.withAlias(
        config.aliasFromPrefix('teacher'),
        preferAlias: true,
      );
      expect(valid.aliasEmail, 'teacher@chd.edu.cn');
      expect(valid.preferAlias, isTrue);

      final unavailable = config.withAlias(
        config.aliasFromPrefix('20221234'),
        preferAlias: true,
      );
      expect(unavailable.aliasEmail, isNull);
      expect(unavailable.preferAlias, isFalse);
    });

    test('换账号邮箱会丢弃别名，改服务器则保留', () {
      final config = chdConfig().withAlias(
        'teacher@chd.edu.cn',
        preferAlias: true,
      );
      final moved = config.copyWith(email: '20229999@chd.edu.cn');
      expect(moved.aliasEmail, isNull);
      expect(moved.preferAlias, isFalse);
      final serverOnly = config.copyWith(imapHost: 'imap.example.com');
      expect(serverOnly.aliasEmail, 'teacher@chd.edu.cn');
      expect(serverOnly.preferAlias, isTrue);
    });
  });

  group('validationError', () {
    test('缺少域名的地址提示输入完整邮箱', () {
      expect(
        MailAccountConfig(
          email: '20221234',
          imapHost: 'imaphz.qiye.163.com',
          imapPort: 993,
          smtpHost: 'smtphz.qiye.163.com',
          smtpPort: 465,
        ).validationError,
        '请输入完整的邮箱地址',
      );
    });

    test('主机为空或含协议、端口时分别提示', () {
      final base = chdConfig();
      expect(
        base.copyWith(imapHost: ' ').validationError,
        '请填写收件服务器地址',
      );
      expect(
        base.copyWith(imapHost: 'imap://mail.example.com').validationError,
        '服务器地址不要包含协议或端口',
      );
      expect(
        base.copyWith(smtpHost: 'smtp:465').validationError,
        '服务器地址不要包含协议或端口',
      );
    });

    test('端口越界提示范围', () {
      final base = chdConfig();
      expect(
        base.copyWith(imapPort: 0).validationError,
        '端口需在 1 到 65535 之间',
      );
      expect(
        base.copyWith(smtpPort: 65536).validationError,
        '端口需在 1 到 65535 之间',
      );
    });
  });

  group('toJson 与 fromJson', () {
    test('校园配置往返保持一致', () {
      final config = chdConfig().withAlias(
        'teacher@chd.edu.cn',
        preferAlias: true,
      );
      expect(MailAccountConfig.fromJson(config.toJson()), config);
    });

    test('序列化写入 schema 2 的发件字段', () {
      final json = chdConfig().toJson();
      expect(json['schema'], 2);
      expect(json['smtpHost'], 'smtphz.qiye.163.com');
      expect(json['smtpSecurity'], 'ssl');
    });

    test('无效别名不会写入序列化结果', () {
      // 模拟存储中出现非完整地址的别名：序列化按 validAlias 归一，不写出无效值。
      final json = chdConfig().withAlias('20221234').toJson();
      expect(json.containsKey('aliasEmail'), isFalse);
      expect(json.containsKey('preferAlias'), isFalse);
    });

    test('兼容 schema 1：缺发件字段时按收件主机推导', () {
      final config = MailAccountConfig.fromJson(<String, dynamic>{
        'email': '20221234@chd.edu.cn',
        'imapHost': 'imaphz.qiye.163.com',
        'imapPort': 993,
      });
      expect(config, isNotNull);
      expect(config!.smtpHost, 'smtphz.qiye.163.com');
      expect(config.smtpPort, 465);
      expect(config.smtpSecurity, MailSecurity.ssl);
    });

    test('非法发件主机回落到推导结果', () {
      final config = MailAccountConfig.fromJson(<String, dynamic>{
        'email': '20221234@chd.edu.cn',
        'imapHost': 'imaphz.qiye.163.com',
        'imapPort': 993,
        'smtpHost': 'smtp://evil.example.com',
      });
      expect(config!.smtpHost, 'smtphz.qiye.163.com');
    });

    test('端口越界或字符串端口按默认值修正', () {
      final broken = MailAccountConfig.fromJson(<String, dynamic>{
        'email': '20221234@chd.edu.cn',
        'imapHost': 'imaphz.qiye.163.com',
        'imapPort': 993,
        'smtpPort': 70000,
      });
      expect(broken!.smtpPort, 465);
      final textual = MailAccountConfig.fromJson(<String, dynamic>{
        'email': '20221234@chd.edu.cn',
        'imapHost': 'imaphz.qiye.163.com',
        'imapPort': '993',
      });
      expect(textual!.imapPort, 993);
    });

    test('缺少必要字段时返回 null', () {
      expect(
        MailAccountConfig.fromJson(<String, dynamic>{
          'imapHost': 'imaphz.qiye.163.com',
          'imapPort': 993,
        }),
        isNull,
      );
      expect(
        MailAccountConfig.fromJson(<String, dynamic>{
          'email': '20221234@chd.edu.cn',
          'imapPort': 993,
        }),
        isNull,
      );
      expect(
        MailAccountConfig.fromJson(<String, dynamic>{
          'email': '20221234@chd.edu.cn',
          'imapHost': 'imaphz.qiye.163.com',
        }),
        isNull,
      );
    });

    test('starttls 缺失端口时取 starttls 默认端口', () {
      final config = MailAccountConfig.fromJson(<String, dynamic>{
        'email': '20221234@chd.edu.cn',
        'imapHost': 'imap.example.com',
        'imapPort': 143,
        'imapSecurity': 'starttls',
        'smtpSecurity': 'starttls',
      });
      expect(config!.imapSecurity, MailSecurity.starttls);
      expect(config.smtpHost, 'smtp.example.com');
      expect(config.smtpPort, 587);
    });

    test('未知加密方式名回落到 ssl', () {
      final config = MailAccountConfig.fromJson(<String, dynamic>{
        'email': '20221234@chd.edu.cn',
        'imapHost': 'imaphz.qiye.163.com',
        'imapPort': 993,
        'imapSecurity': 'plain',
      });
      expect(config!.imapSecurity, MailSecurity.ssl);
    });

    test('存储的跨域名别名不会成为有效别名', () {
      final config = MailAccountConfig.fromJson(<String, dynamic>{
        'email': '20221234@chd.edu.cn',
        'imapHost': 'imaphz.qiye.163.com',
        'imapPort': 993,
        'aliasEmail': 'teacher@example.com',
        'preferAlias': true,
      });
      expect(config!.validAlias, isNull);
      expect(config.preferAlias, isFalse);
    });
  });

  group('mailAddressKey', () {
    test('地址键去空白并转小写', () {
      expect(mailAddressKey('  Teacher@CHD.EDU.CN '), 'teacher@chd.edu.cn');
    });
  });
}
