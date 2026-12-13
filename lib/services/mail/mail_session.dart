import 'dart:async';

import 'package:flutter/foundation.dart';

import '../logging/logger.dart';
import '../privacy_agreement_service.dart';
import 'enough_mail_sender.dart';
import 'enough_mail_transport.dart';
import 'mail_cache.dart';
import 'mail_compose.dart';
import 'mail_config.dart';
import 'mail_config_store.dart';
import 'mail_credential_store.dart';
import 'mail_error.dart';
import 'mail_models.dart';
import 'mail_transport.dart';

@immutable
class MailSessionState {
  final MailAccountConfig? config;
  final List<MailFolder> folders;
  final bool hasCredential;

  const MailSessionState({
    this.config,
    this.folders = const [],
    this.hasCredential = false,
  });

  static const initial = MailSessionState();

  bool get isConfigured => config != null && hasCredential;

  MailFolder? get inbox {
    for (final folder in folders) {
      if (folder.role == MailFolderRole.inbox) return folder;
    }
    return folders.isEmpty ? null : folders.first;
  }

  MailSessionState copyWith({
    MailAccountConfig? config,
    List<MailFolder>? folders,
    bool? hasCredential,
  }) {
    return MailSessionState(
      config: config ?? this.config,
      folders: folders ?? this.folders,
      hasCredential: hasCredential ?? this.hasCredential,
    );
  }
}

/// 邮箱会话：唯一持有收信连接、发送器、凭证读取与串行命令队列的宿主入口。
///
/// 页面只通过本类的方法与 [state] 交互，不接触 `enough_mail` 或密码。
class MailSession {
  MailSession({
    MailTransport? transport,
    MailSender? sender,
    MailAliasEnvelope? aliasEnvelope,
    MailConfigStore? configStore,
    MailCredentialStore? credentialStore,
    MailCache? cache,
    Future<bool> Function()? isPrivacyAccepted,
    Listenable? privacyRevision,
    Duration idleTimeout = const Duration(seconds: 60),
  }) : _transport = transport ?? const EnoughMailTransport(),
       _sender = sender ?? EnoughMailSender(aliasEnvelope: aliasEnvelope),
       _aliasEnvelope = aliasEnvelope,
       _configStore = configStore ?? MailConfigStore(),
       _credentials = credentialStore ?? MailCredentialStore(),
       _cache = cache ?? MailCache(),
       _isPrivacyAccepted =
           isPrivacyAccepted ?? PrivacyAgreementService.isAccepted,
       _privacyRevision = privacyRevision,
       _idleTimeout = idleTimeout {
    _privacyRevision?.addListener(_onPrivacyChanged);
  }

  static final MailSession instance = MailSession(
    // 网易企业邮箱（qiye.163.com）要求 SMTP MAIL FROM 与认证账号一致，
    // 并支持直接使用已绑定别名及主账号密码/授权码认证发信。
    aliasEnvelope: MailAliasEnvelope.alias,
    privacyRevision: PrivacyAgreementService.revision,
  );

  final ValueNotifier<MailSessionState> state = ValueNotifier(
    MailSessionState.initial,
  );

  /// 任何会影响首页焦点或未读数的变更都会递增。
  final ValueNotifier<int> revision = ValueNotifier(0);

  final MailTransport _transport;
  final MailSender _sender;
  final MailAliasEnvelope? _aliasEnvelope;
  final MailConfigStore _configStore;
  final MailCredentialStore _credentials;
  final MailCache _cache;
  final Future<bool> Function() _isPrivacyAccepted;
  final Listenable? _privacyRevision;
  final Duration _idleTimeout;

  MailAccountConfig? _config;
  MailConnection? _connection;
  Timer? _idleTimer;
  final _SerialQueue _accountQueue = _SerialQueue();
  final _SerialQueue _imapQueue = _SerialQueue();
  final _SerialQueue _sendQueue = _SerialQueue();
  Future<void>? _initialization;
  int _epoch = 0;

  void dispose() {
    _privacyRevision?.removeListener(_onPrivacyChanged);
  }

  void _onPrivacyChanged() {
    unawaited(_handlePrivacyChanged());
  }

  Future<void> _handlePrivacyChanged() async {
    final bool accepted;
    try {
      accepted = await _isPrivacyAccepted();
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: '检查邮箱隐私协议状态失败');
      return;
    }
    if (accepted) return;
    ++_epoch;
    await _dropConnection();
    if (state.value.folders.isNotEmpty) {
      state.value = state.value.copyWith(folders: const []);
      _bumpRevision();
    }
  }

  bool _isCurrentOwner(int epoch, MailAccountConfig? config) =>
      config != null && _epoch == epoch && _config?.email == config.email;

  Future<void> initialize() => _initialization ??= _runInitialize();

  Future<void> _runInitialize() async {
    try {
      await _loadInitialState();
    } catch (_) {
      _initialization = null;
      rethrow;
    }
  }

  Future<void> _loadInitialState() async {
    final config = await _configStore.read();
    final hasCredential =
        config != null && await _credentials.hasCredential(config.email);
    _config = config;
    state.value = MailSessionState(
      config: config,
      hasCredential: hasCredential,
    );
  }

  Future<void> _requirePrivacyAccepted() async {
    if (!await _isPrivacyAccepted()) {
      throw const MailException(MailErrorKind.rejected, '');
    }
  }

  bool get canUseAlias =>
      _aliasEnvelope != null && (_config?.usesCampusSmtp ?? false);

  String? get senderAlias => canUseAlias ? _config?.validAlias : null;

  List<String> get senderAddresses => [
    if (_config case final config?) config.email,
    if (senderAlias case final alias?) alias,
  ];

  String? get defaultSenderAddress {
    final config = _config;
    if (config == null) return null;
    return (canUseAlias && config.preferAlias ? config.validAlias : null) ??
        config.email;
  }

  String? replySenderAddress(MailHeader header) {
    final recipients = {
      for (final address in [...header.to, ...header.cc])
        mailAddressKey(address.address),
    };
    final matches = senderAddresses.where(
      (address) => recipients.contains(mailAddressKey(address)),
    );
    return matches.length == 1 ? matches.first : defaultSenderAddress;
  }

  Future<void> updateAlias({
    required String accountEmail,
    required String? alias,
    bool preferAlias = false,
  }) => _accountQueue.run(() async {
    await initialize();
    final config = _config;
    if (config == null ||
        mailAddressKey(config.email) != mailAddressKey(accountEmail) ||
        !canUseAlias ||
        !state.value.hasCredential) {
      throw const MailException(MailErrorKind.rejected, '当前邮箱无法设置别名');
    }
    final address = alias == null ? null : config.aliasFromPrefix(alias);
    if (alias != null && address == null) {
      throw const MailException(MailErrorKind.rejected, '别名不可用');
    }
    final updated = config.withAlias(address, preferAlias: preferAlias);
    await _configStore.save(updated);
    _config = updated;
    state.value = state.value.copyWith(config: updated);
  });

  Future<void> configure(MailAccountConfig config, String secret) =>
      _accountQueue.run(() async {
        await initialize();
        final validation = config.validationError;
        if (validation != null) {
          throw MailException(MailErrorKind.notConfigured, validation);
        }
        final normalizedSecret = secret.trim();
        if (normalizedSecret.isEmpty) {
          throw const MailException(
            MailErrorKind.invalidCredentials,
            '请输入密码或授权码',
          );
        }

        final folders = await testConnection(config, normalizedSecret);

        final previous = _config;
        final previousEmail = previous?.email;
        config =
            previous != null &&
                    previousEmail != null &&
                    mailAddressKey(previousEmail) == mailAddressKey(config.email)
                ? config.withAlias(
                  previous.validAlias,
                  preferAlias: previous.preferAlias,
                )
                : config.withAlias(null);
        ++_epoch;
        await _dropConnection();
        await _configStore.save(config);
        await _credentials.save(config.email, normalizedSecret);
        if (previousEmail != null && previousEmail != config.email) {
          await _cache.clear(previousEmail);
        }
        await _cache.writeFolders(config.email, folders);
        _config = config;
        state.value = state.value.copyWith(
          config: config,
          hasCredential: true,
          folders: folders,
        );
        _bumpRevision();
      });

  /// 修改服务器地址等非机密配置；邮箱不变时保留已保存的密码，保存前先验证连通性。
  Future<void> updateConfig(MailAccountConfig config) =>
      _accountQueue.run(() async {
        await initialize();
        final validation = config.validationError;
        if (validation != null) {
          throw MailException(MailErrorKind.notConfigured, validation);
        }
        final existing = _config;
        final secret = await _credentials.readSecret(config.email);
        if (existing == null ||
            mailAddressKey(existing.email) != mailAddressKey(config.email) ||
            secret == null) {
          throw const MailException(
            MailErrorKind.invalidCredentials,
            '请输入密码或授权码',
          );
        }

        config = config.withAlias(
          existing.validAlias,
          preferAlias: existing.preferAlias,
        );
        final folders = await testConnection(config, secret);

        ++_epoch;
        await _dropConnection();
        await _configStore.save(config);
        await _cache.writeFolders(config.email, folders);
        _config = config;
        state.value = state.value.copyWith(
          config: config,
          hasCredential: true,
          folders: folders,
        );
        _bumpRevision();
      });

  /// 仅读取本地未过期文件夹缓存，不发起任何网络连接。
  Future<List<MailFolder>?> readCachedFolders() async {
    await initialize();
    if (!await _isPrivacyAccepted()) return null;
    final config = _config;
    if (config == null || !state.value.hasCredential) return null;
    final cached = await _cache.readFolders(config.email);
    if (cached == null || cached.folders.isEmpty) return null;
    if (_config?.email == config.email && state.value.folders.isEmpty) {
      state.value = state.value.copyWith(folders: cached.folders);
    }
    return cached.folders;
  }

  /// 仅读取本地未过期邮件头缓存，不发起任何网络连接。
  Future<List<MailHeader>?> readCachedHeaders(String folderPath) async {
    await initialize();
    if (!await _isPrivacyAccepted()) return null;
    final config = _config;
    if (config == null || !state.value.hasCredential) return null;
    final cached = await _cache.readHeaders(config.email, folderPath, 0);
    return cached?.items;
  }

  /// 仅验证连通性与凭证，不保存任何内容。
  Future<List<MailFolder>> testConnection(
    MailAccountConfig config,
    String secret,
  ) async {
    await _requirePrivacyAccepted();
    final connection = await _transport.connect(config, secret.trim());
    try {
      return await connection.listFolders();
    } finally {
      try {
        await connection.close();
      } on Object catch (error, stackTrace) {
        AppLogger.error(error, stackTrace: stackTrace, context: '关闭邮箱测试连接失败');
      }
    }
  }

  Future<List<MailFolder>> refreshFolders() async {
    final config = _config;
    final epoch = _epoch;
    try {
      final folders = await _withConnection(
        (connection) => connection.listFolders(),
        retry: true,
      );
      if (config != null && _isCurrentOwner(epoch, config)) {
        await _cache.writeFolders(config.email, folders);
        state.value = state.value.copyWith(folders: folders);
        _bumpRevision();
      }
      return folders;
    } on MailException catch (error) {
      if (config != null &&
          _isCurrentOwner(epoch, config) &&
          error.isRetryable) {
        final cached = await _cache.readFolders(config.email);
        if (cached != null &&
            cached.folders.isNotEmpty &&
            _isCurrentOwner(epoch, config)) {
          state.value = state.value.copyWith(folders: cached.folders);
          return cached.folders;
        }
      }
      rethrow;
    }
  }

  Future<MailPage> loadHeaders(
    String folderPath, {
    int? beforeUid,
    int limit = 20,
  }) async {
    final config = _config;
    final epoch = _epoch;
    final cacheKey = beforeUid ?? 0;
    try {
      final page = await _withConnection(
        (connection) => connection.fetchHeaders(
          folderPath,
          beforeUid: beforeUid,
          limit: limit,
        ),
        retry: true,
      );
      if (config != null && _isCurrentOwner(epoch, config)) {
        await _cache.writeHeaders(
          config.email,
          folderPath,
          cacheKey,
          page.items,
        );
      }
      return page;
    } on MailException catch (error) {
      if (config != null &&
          _isCurrentOwner(epoch, config) &&
          error.isRetryable) {
        final cached = await _cache.readHeaders(
          config.email,
          folderPath,
          cacheKey,
        );
        if (cached != null && _isCurrentOwner(epoch, config)) {
          return MailPage(
            items: cached.items,
            nextBeforeUid: null,
            hasMore: false,
          );
        }
      }
      rethrow;
    }
  }

  Future<MailBody> loadBody(
    String folderPath,
    int uid, {
    bool forceRefresh = false,
  }) async {
    final config = _config;
    final epoch = _epoch;
    if (!forceRefresh && config != null && _isCurrentOwner(epoch, config)) {
      final cached = await _cache.readBody(config.email, folderPath, uid);
      final hasInlineCid =
          cached?.html?.toLowerCase().contains('cid:') ?? false;
      if (cached != null && !hasInlineCid && _isCurrentOwner(epoch, config)) {
        return cached;
      }
    }
    try {
      final body = await _withConnection(
        (connection) => connection.fetchBody(folderPath, uid),
        retry: true,
      );
      if (config != null && _isCurrentOwner(epoch, config)) {
        await _cache.writeBody(config.email, folderPath, uid, body);
      }
      return body;
    } on MailException catch (error) {
      if (config != null &&
          _isCurrentOwner(epoch, config) &&
          error.isRetryable) {
        final cached = await _cache.readBody(config.email, folderPath, uid);
        if (cached != null && _isCurrentOwner(epoch, config)) return cached;
      }
      rethrow;
    }
  }

  Future<Uint8List> downloadAttachment(
    String folderPath,
    int uid,
    MailAttachment attachment,
  ) async {
    final config = _config;
    final epoch = _epoch;
    if (config != null && _isCurrentOwner(epoch, config)) {
      final cached = await _cache.readAttachment(
        config.email,
        folderPath,
        uid,
        attachment.fetchId,
      );
      if (cached != null && _isCurrentOwner(epoch, config)) return cached;
    }
    try {
      final bytes = await _withConnection(
        (connection) => connection.downloadAttachment(
          folderPath,
          uid,
          attachment.fetchId,
          knownSize: attachment.size,
        ),
        retry: true,
      );
      if (config != null && _isCurrentOwner(epoch, config)) {
        await _cache.writeAttachment(
          config.email,
          folderPath,
          uid,
          attachment.fetchId,
          bytes,
        );
      }
      return bytes;
    } on MailException catch (error) {
      if (config != null &&
          _isCurrentOwner(epoch, config) &&
          error.isRetryable) {
        final cached = await _cache.readAttachment(
          config.email,
          folderPath,
          uid,
          attachment.fetchId,
        );
        if (cached != null && _isCurrentOwner(epoch, config)) return cached;
      }
      rethrow;
    }
  }

  Future<void> setSeen(
    String folderPath,
    int uid,
    bool seen, {
    bool? previousSeen,
  }) async {
    final config = _config;
    final epoch = _epoch;
    await _withConnection(
      (connection) => connection.setSeen(folderPath, uid, seen),
    );
    if (config != null && _isCurrentOwner(epoch, config)) {
      await _cache.updateHeaderSeen(config.email, folderPath, uid, seen);
      if (previousSeen != null && previousSeen != seen) {
        await _adjustUnreadCount(
          config.email,
          folderPath,
          seen ? -1 : 1,
        );
      }
    }
    _bumpRevision();
  }

  /// 删除指定邮件（默认移入已删除；已在已删除或 [permanent] 为真时彻底删除）。
  Future<void> deleteMessage(
    String folderPath,
    int uid, {
    bool permanent = false,
    bool wasUnread = false,
  }) async {
    final config = _config;
    final epoch = _epoch;
    await _withConnection(
      (connection) =>
          connection.deleteMessage(folderPath, uid, permanent: permanent),
    );
    if (config != null && _isCurrentOwner(epoch, config)) {
      await _cache.deleteBody(config.email, folderPath, uid);
      await _cache.clearFolderHeaders(config.email, folderPath);
      if (wasUnread) {
        await _adjustUnreadCount(config.email, folderPath, -1);
      }
    }
    _bumpRevision();
  }

  Future<void> _adjustUnreadCount(
    String email,
    String folderPath,
    int delta,
  ) async {
    final folders = state.value.folders;
    if (folders.isEmpty) return;
    var changed = false;
    int? updatedInboxUnread;
    final updated = [
      for (final folder in folders)
        if (folder.path == folderPath)
          () {
            final nextUnread = (folder.unread + delta).clamp(0, 999999);
            if (nextUnread != folder.unread) changed = true;
            if (folder.role == MailFolderRole.inbox) {
              updatedInboxUnread = nextUnread;
            }
            return folder.copyWith(unread: nextUnread);
          }()
        else
          folder,
    ];
    if (!changed) return;
    await _cache.writeFolders(email, updated);
    state.value = state.value.copyWith(folders: updated);
    if (updatedInboxUnread != null) {
      await _cache.writeFocusUnread(email, updatedInboxUnread!);
    }
  }

  /// 发送一封纯文本邮件。
  ///
  /// SMTP 使用独立连接与独立串行队列，不阻塞收信；SMTP 投递后由网易企业邮
  /// 服务端自动存入「已发送」，客户端仅清理本地「已发送」邮件头缓存并递增版本。
  Future<void> send(MailDraft draft) {
    return _sendQueue.run(() async {
      await initialize();
      final config = _config;
      if (config == null) throw MailException.notConfigured();
      final epoch = _epoch;
      final validation = draft.validationError;
      if (validation != null) {
        throw MailException(MailErrorKind.rejected, validation);
      }
      await _requirePrivacyAccepted();
      final secret = await _credentials.readSecret(config.email);
      if (secret == null) {
        throw const MailException(
          MailErrorKind.invalidCredentials,
          '请重新输入邮箱密码或授权码',
        );
      }
      final current = _config;
      if (current == null || !_isCurrentOwner(epoch, config)) {
        throw const MailException(MailErrorKind.rejected, '邮箱设置已变更，请确认后重试');
      }
      final sender = draft.senderAddress;
      if (sender != null &&
          !senderAddresses.any(
            (address) => mailAddressKey(address) == mailAddressKey(sender),
          )) {
        throw const MailException(MailErrorKind.rejected, '发件地址不可用，请重选发件人');
      }
      await _sender.send(current, secret, draft);
      if (_isCurrentOwner(epoch, current)) {
        for (final folder in state.value.folders) {
          if (folder.role == MailFolderRole.sent) {
            await _cache.clearFolderHeaders(current.email, folder.path);
          }
        }
      }
      _bumpRevision();
    });
  }

  /// 首页焦点使用的轻量未读检查：单独短连接，不复用页面连接。
  Future<int> checkUnread() async {
    await initialize();
    if (!await _isPrivacyAccepted()) return 0;
    final config = _config;
    if (config == null) return 0;
    final secret = await _credentials.readSecret(config.email);
    if (secret == null) return 0;

    MailConnection? connection;
    try {
      connection = await _transport.connect(config, secret);
      return await connection.unreadCount('INBOX');
    } finally {
      try {
        await connection?.close();
      } on Object catch (error, stackTrace) {
        AppLogger.error(
          error,
          stackTrace: stackTrace,
          context: '关闭邮箱未读检查连接失败',
        );
      }
    }
  }

  /// 在焦点摘要等本地持久化更新完成后通知首页监听刷新。
  void notifyUpdated() => _bumpRevision();

  Future<void> signOut() => _accountQueue.run(() async {
    final init = _initialization;
    if (init != null) {
      try {
        await init;
      } on Object catch (error, stackTrace) {
        AppLogger.error(error, stackTrace: stackTrace, context: '退出邮箱前等待初始化失败');
      }
    }
    ++_epoch;
    final config = _config ?? await _configStore.read();
    await _dropConnection();
    await _credentials.clear();
    await _configStore.clear();
    if (config != null) {
      await _cache.clear(config.email);
    }
    _config = null;
    _initialization = null;
    state.value = MailSessionState.initial;
    _bumpRevision();
  });

  Future<void> clearCache() async {
    final config = _config;
    if (config == null) return;
    await _cache.clear(config.email);
    _bumpRevision();
  }

  Future<MailCacheStats> cacheStats() async {
    final config = _config;
    if (config == null) return MailCacheStats.empty;
    return _cache.stats(config.email);
  }

  /// 测试用：关闭空闲连接。
  @visibleForTesting
  Future<void> shutdown() => _dropConnection();

  Future<T> _withConnection<T>(
    Future<T> Function(MailConnection connection) action, {
    bool retry = false,
  }) {
    return _imapQueue.run(() async {
      _pauseIdle();
      try {
        try {
          final connection = await _ensureConnection();
          return await action(connection);
        } on MailException catch (error) {
          if (!retry || !error.isRetryable) rethrow;
          await _dropConnection();
          final connection = await _ensureConnection();
          return action(connection);
        }
      } finally {
        _resumeIdle();
      }
    });
  }

  Future<MailConnection> _ensureConnection() async {
    final existing = _connection;
    if (existing != null) return existing;
    await _requirePrivacyAccepted();
    final config = _config;
    if (config == null) throw MailException.notConfigured();
    final epoch = _epoch;
    final expectedEmail = config.email;
    final secret = await _credentials.readSecret(expectedEmail);
    if (secret == null) {
      throw const MailException(
        MailErrorKind.invalidCredentials,
        '请重新输入邮箱密码或授权码',
      );
    }
    final connection = await _transport.connect(config, secret);
    if (_epoch != epoch || _config?.email != expectedEmail) {
      try {
        await connection.close();
      } on Object catch (error, stackTrace) {
        AppLogger.error(error, stackTrace: stackTrace, context: '关闭失效邮箱连接失败');
      }
      throw MailException.notConfigured();
    }
    _connection = connection;
    return connection;
  }

  void _pauseIdle() {
    _idleTimer?.cancel();
    _idleTimer = null;
  }

  void _resumeIdle() {
    _pauseIdle();
    if (_connection == null || _idleTimeout <= Duration.zero) return;
    _idleTimer = Timer(_idleTimeout, () {
      unawaited(_dropConnection());
    });
  }

  Future<void> _dropConnection() async {
    _pauseIdle();
    final connection = _connection;
    _connection = null;
    if (connection == null) return;
    try {
      await connection.close();
    } on Object catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: '关闭邮箱连接失败');
    }
  }

  void _bumpRevision() => revision.value++;
}

class _SerialQueue {
  Future<void> _tail = Future.value();

  Future<T> run<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _tail = _tail
        .then((_) async {
          try {
            completer.complete(await action());
          } catch (error, stackTrace) {
            completer.completeError(error, stackTrace);
          }
        })
        .catchError((Object _) {});
    return completer.future;
  }
}
