import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';

import '../capabilities/academic_schedule/friend_schedule_format.dart';
import '../capabilities/academic_schedule/friend_schedule_validator.dart';
import 'app_remote_services_service.dart';
import 'auth_service.dart';
import 'friend_schedule_transfer_codec.dart';
import 'privacy_agreement_service.dart';
import 'public_http_client.dart';
import 'supabase/supabase_privacy_gate.dart';
import 'supabase/supabase_project_config.dart';

class FriendScheduleTransferException implements Exception {
  const FriendScheduleTransferException(this.code);
  final String code;
  String get message => switch (code) {
    'consent_required' => AppRemoteServicesDisabledException.gateMessage,
    'state_changed' => '操作已中断，请重新打开页面。',
    'invalid_student_id' => '请填写完整的好友学号。',
    'account_required' => '请先登录校园账号，再分享或接收课表。',
    'share_unavailable' => '这次分享已无法接收，请核对学号或让好友重新发送。',
    'rate_limited' => '操作太频繁，请稍后再试。',
    'capacity_reached' => '分享服务暂时繁忙，请稍后再试。',
    'conflict' => '请撤回这次分享后重新发送。',
    'inbox_full' => '请先保存或删除已接收的课表，再接收新课表。',
    'outbox_full' => '待处理的分享过多，请先撤回不需要的分享。',
    'invalid_document' => '这份课表无法打开，请让好友重新发送。',
    _ => '暂时无法完成，请稍后重试。',
  };
  @override
  String toString() => 'FriendScheduleTransferException';
}

class FriendScheduleTransferRecord {
  const FriendScheduleTransferRecord(
    this.id,
    this.document, {
    this.confirmed = false,
  });
  final String id;
  final FriendScheduleDocument document;
  final bool confirmed;
}

class FriendScheduleOutgoingShare {
  const FriendScheduleOutgoingShare(
    this.id,
    this.recipientStudentId,
    this.expiresAt,
  );
  final String id;
  final String recipientStudentId;
  final DateTime? expiresAt;
}

class FriendScheduleInboxItem {
  const FriendScheduleInboxItem(this.shareId, this.expiresAt);
  final String shareId;
  final DateTime expiresAt;
}

/// Public external service: no CampusSession, Account, cookie or school token.
/// Routing/receipt metadata is in secure storage; received documents live in a
/// separate private inbox and survive cancelled previews and process restarts.
class FriendScheduleTransferService {
  FriendScheduleTransferService({
    SupabaseEndpointConfig? config,
    PublicHttpClient? http,
    Future<Directory> Function()? directory,
    Future<bool> Function()? allowed,
    int Function()? epoch,
    Future<String?> Function(String)? readSecret,
    Future<Iterable<String>> Function()? listSecrets,
    Future<void> Function(String, String)? writeSecret,
    Future<void> Function(String)? deleteSecret,
    Future<String?> Function()? studentId,
    DateTime Function()? clock,
  }) : _config = config ?? SupabaseEndpointConfig.fromEnvironment(),
       _http = http ?? PublicHttpClient(),
       _ownsHttp = http == null,
       _directory = directory ?? getApplicationSupportDirectory,
       _clock = clock ?? DateTime.now,
       _studentId =
           studentId ??
           (() async => (await AuthService.getCurrentAccount())?.uid),
       _allowed = allowed ?? _defaultAllowed,
       _epoch =
           epoch ??
           (() =>
               PrivacyAgreementService.revision.value * 1000000 +
               AppRemoteServicesService.revision.value +
               AuthService.identityRevision),
       _read =
           readSecret ?? ((key) => const FlutterSecureStorage().read(key: key)),
       _listSecrets =
           listSecrets ??
           (() async => (await const FlutterSecureStorage().readAll()).keys
               .where((key) => key.startsWith(_secretPrefix))
               .toList(growable: false)),
       _write =
           writeSecret ??
           ((key, value) =>
               const FlutterSecureStorage().write(key: key, value: value)),
       _delete =
           deleteSecret ??
           ((key) => const FlutterSecureStorage().delete(key: key));

  static const _secretPrefix = 'friends.transfer.v2.';

  static Future<bool> _defaultAllowed() async =>
      await SupabasePrivacyGate.isAccepted() &&
      await AppRemoteServicesService.isEnabled();

  final SupabaseEndpointConfig? _config;
  final PublicHttpClient _http;
  final bool _ownsHttp;
  final Future<Directory> Function() _directory;
  final DateTime Function() _clock;
  final Future<String?> Function() _studentId;
  final Future<bool> Function() _allowed;
  final int Function() _epoch;
  final Future<String?> Function(String) _read;
  final Future<Iterable<String>> Function() _listSecrets;
  final Future<void> Function(String, String) _write;
  final Future<void> Function(String) _delete;
  bool _closed = false;
  Future<void> _tail = Future.value();

  // Serialize operations across a flow so two receive taps cannot allocate
  // different receipts. The UI also single-flights the whole exchange flow.
  Future<T> _serial<T>(Future<T> Function() run) {
    final next = _tail.then((_) => run());
    _tail = next.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return next;
  }

  Future<void> _check(int epoch) async {
    if (_config == null) {
      throw const FriendScheduleTransferException('service_unavailable');
    }
    if (_closed || epoch != _epoch()) {
      throw const FriendScheduleTransferException('state_changed');
    }
    if (!await _allowed()) {
      throw const FriendScheduleTransferException('consent_required');
    }
    if (epoch != _epoch()) {
      throw const FriendScheduleTransferException('state_changed');
    }
  }

  static bool isStudentId(String value) =>
      RegExp(r'^[0-9]{6,20}$').hasMatch(value);

  Future<String?> currentStudentId() async {
    final id = (await _studentId())?.trim() ?? '';
    return isStudentId(id) ? id : null;
  }

  Future<String> _ownStudentId() async {
    final id = (await _studentId())?.trim() ?? '';
    if (!isStudentId(id)) {
      throw const FriendScheduleTransferException('account_required');
    }
    return id;
  }

  Future<void> _owner(Map<String, dynamic> meta, String field) async {
    if (meta[field] != await _ownStudentId()) {
      throw const FriendScheduleTransferException('account_required');
    }
  }

  Future<Map<String, dynamic>> _request(
    String action,
    Map<String, dynamic> fields,
    int epoch,
  ) async {
    await _check(epoch);
    try {
      final response = await _http.postJsonBounded(
        _config!.functionUri('schedule-shares'),
        body: {'action': action, ...fields},
        headers: _config.authHeaders,
        maxResponseBytes: 1401200,
        timeout: const Duration(seconds: 25),
      );
      await _check(epoch);
      final body = PublicHttpClient.decodeJsonMap(
        utf8.decode(response.bodyBytes),
      );
      if (response.statusCode != 200) {
        final code = body['code'];
        throw FriendScheduleTransferException(
          const {
                'share_unavailable',
                'rate_limited',
                'capacity_reached',
                'conflict',
              }.contains(code)
              ? code as String
              : 'service_unavailable',
        );
      }
      return body;
    } on FriendScheduleTransferException {
      rethrow;
    } on Object {
      throw const FriendScheduleTransferException('service_unavailable');
    }
  }

  Map<String, dynamic> _address(Map<String, dynamic> meta) => {
    'shareId': meta['shareId'],
    'senderStudentId': meta['senderStudentId'],
    'recipientStudentId': meta['recipientStudentId'],
    'secret': meta['secret'],
  };
  String _id(String shareId) =>
      sha256.convert(utf8.encode('${_config!.baseUrl}|$shareId')).toString();
  String _secretKey(String id, [String suffix = 'in']) =>
      '$_secretPrefix$suffix.$id';
  Future<File> _file(String id, String suffix) async {
    if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(id) ||
        !const {'in', 'out'}.contains(suffix)) {
      throw const FormatException('invalid_record');
    }
    final directory = Directory(
      '${(await _directory()).path}/friend_schedule_transfers',
    );
    await directory.create(recursive: true);
    return File('${directory.path}/$id.$suffix');
  }

  Future<Map<String, dynamic>> _metadata(
    String id, [
    String suffix = 'in',
  ]) async {
    final value = await _read(_secretKey(id, suffix));
    if (value == null) {
      throw const FriendScheduleTransferException('invalid_document');
    }
    final meta = _parseMetadata(value, id, suffix);
    if (meta == null || meta['origin'] != _config?.baseUrl.toString()) {
      throw const FriendScheduleTransferException('invalid_document');
    }
    return meta;
  }

  Future<void> _saveMeta(
    String id,
    Map<String, dynamic> value, [
    String suffix = 'in',
  ]) => _write(_secretKey(id, suffix), jsonEncode(value));
  Future<void> _atomic(File file, String value) async {
    final pending = File('${file.path}.tmp');
    await pending.writeAsString(value, flush: true);
    if (await pending.readAsString() != value) {
      throw const FileSystemException('inbox_write_failed');
    }
    // Never overwrite a successfully received document on retry.
    if (await file.exists()) {
      await pending.delete();
      return;
    }
    await pending.rename(file.path);
  }

  Future<FriendScheduleOutgoingShare> prepare(
    FriendScheduleDocument document, {
    required String recipientStudentId,
  }) => _serial(() async {
    final epoch = _epoch();
    await _check(epoch);
    if (!isStudentId(recipientStudentId)) {
      throw const FriendScheduleTransferException('invalid_student_id');
    }
    final sender = await _ownStudentId();
    final encoded = encodeFriendSchedule(document);
    if (!validateFriendScheduleBytes(utf8.encode(encoded)).isValid) {
      throw const FriendScheduleTransferException('invalid_document');
    }
    await _checkCapacity('out');
    final cipher = FriendScheduleTransferCipher.create();
    final id = _id(cipher.token);
    await _saveMeta(id, {
      'origin': _config!.baseUrl.toString(),
      'shareId': cipher.token,
      'key': cipher.key,
      'senderStudentId': sender,
      'recipientStudentId': recipientStudentId,
      'secret': FriendScheduleTransferCipher.randomToken(),
      'expiresAt': null,
      'sourceId': document.sourceId,
      'preparedAt': _clock().toUtc().toIso8601String(),
    }, 'out');
    await _atomic(await _file(id, 'out'), cipher.encrypt(utf8.encode(encoded)));
    return FriendScheduleOutgoingShare(id, recipientStudentId, null);
  });
  Future<FriendScheduleOutgoingShare> publish(String id) => _serial(() async {
    final epoch = _epoch();
    final meta = await _metadata(id, 'out');
    await _owner(meta, 'senderStudentId');
    if (_clock().toUtc().difference(
          DateTime.parse(meta['preparedAt'] as String),
        ) >=
        const Duration(hours: 24)) {
      throw const FriendScheduleTransferException('share_unavailable');
    }
    final payload = await (await _file(id, 'out')).readAsString();
    final body = await _request('create', {
      ..._address(meta),
      'payload': payload,
      'key': meta['key'],
    }, epoch);
    final expires = DateTime.parse(body['expiresAt'] as String).toUtc();
    meta['expiresAt'] = expires.toIso8601String();
    await _saveMeta(id, meta, 'out');
    return FriendScheduleOutgoingShare(
      id,
      meta['recipientStudentId'] as String,
      expires,
    );
  });
  Future<void> revoke(String id) => _serial(() async {
    final meta = await _metadata(id, 'out');
    await _owner(meta, 'senderStudentId');
    try {
      await _request('revoke', _address(meta), _epoch());
    } on FriendScheduleTransferException catch (error) {
      if (error.code != 'share_unavailable') rethrow;
    }
    await _forget(id, 'out');
  });
  Future<List<FriendScheduleInboxItem>> inbox(String senderStudentId) =>
      _serial(() async {
        if (!isStudentId(senderStudentId)) {
          throw const FriendScheduleTransferException('invalid_student_id');
        }
        final epoch = _epoch();
        final own = await _ownStudentId();
        final body = await _request('list', {
          'senderStudentId': senderStudentId,
          'recipientStudentId': own,
        }, epoch);
        final items = body['items'];
        if (items is! List || items.length > 500) {
          throw const FriendScheduleTransferException('invalid_document');
        }
        return items.map((item) {
          if (item is! Map ||
              item['shareId'] is! String ||
              !RegExp(r'^[a-f0-9]{64}$').hasMatch(item['shareId'] as String)) {
            throw const FriendScheduleTransferException('invalid_document');
          }
          return FriendScheduleInboxItem(
            item['shareId'] as String,
            DateTime.parse(item['expiresAt'] as String),
          );
        }).toList();
      });
  Future<FriendScheduleTransferRecord> receive(
    String shareId, {
    required String senderStudentId,
    required DateTime expiresAt,
  }) => _serial(() async {
    final epoch = _epoch();
    await _check(epoch);
    if (!isStudentId(senderStudentId) ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(shareId)) {
      throw const FriendScheduleTransferException('invalid_student_id');
    }
    final recipient = await _ownStudentId();
    final id = _id(shareId);
    final file = await _file(id, 'in');
    if (await file.exists()) {
      final meta = await _metadata(id);
      await _owner(meta, 'recipientStudentId');
      return _received(id, file, meta);
    }
    if (!expiresAt.isAfter(_clock().toUtc())) {
      await _forget(id, 'in');
      throw const FriendScheduleTransferException('share_unavailable');
    }
    await _checkCapacity('in');
    if (await _read(_secretKey(id)) == null) {
      await _saveMeta(id, {
        'origin': _config!.baseUrl.toString(),
        'shareId': shareId,
        'senderStudentId': senderStudentId,
        'recipientStudentId': recipient,
        'secret': FriendScheduleTransferCipher.randomToken(),
        'confirmed': false,
        'expiresAt': expiresAt.toUtc().toIso8601String(),
      });
    }
    final meta = await _metadata(id);
    await _owner(meta, 'recipientStudentId');
    if (meta['senderStudentId'] != senderStudentId) {
      throw const FriendScheduleTransferException('share_unavailable');
    }
    late final Map<String, dynamic> body;
    try {
      body = await _request('claim', _address(meta), epoch);
    } on FriendScheduleTransferException catch (error) {
      if (error.code == 'share_unavailable') await _forget(id, 'in');
      rethrow;
    }
    final plaintext = FriendScheduleTransferCipher(
      shareId,
      body['key'] as String,
    ).decrypt(body['payload'] as String);
    if (validateFriendScheduleBytes(plaintext).document == null) {
      throw const FriendScheduleTransferException('invalid_document');
    }
    await _check(epoch);
    await _atomic(file, utf8.decode(plaintext));
    return _received(id, file, meta);
  });
  Future<FriendScheduleTransferRecord> _received(
    String id,
    File file,
    Map<String, dynamic> meta,
  ) async {
    return FriendScheduleTransferRecord(
      id,
      await _document(file, meta, 'in'),
      confirmed: meta['confirmed'] == true,
    );
  }

  Future<FriendScheduleDocument> _document(
    File file,
    Map<String, dynamic> meta,
    String suffix,
  ) async {
    final limit =
        suffix == 'in' ? FriendScheduleLimits.maxDocumentBytes : 1400000;
    if (await file.length() > limit) {
      throw const FriendScheduleTransferException('invalid_document');
    }
    final bytes =
        suffix == 'in'
            ? await file.readAsBytes()
            : FriendScheduleTransferCipher(
              meta['shareId'] as String,
              meta['key'] as String,
            ).decrypt(await file.readAsString());
    final document = validateFriendScheduleBytes(bytes).document;
    if (document == null) {
      throw const FriendScheduleTransferException('invalid_document');
    }
    return document;
  }

  Future<void> confirm(String id) => _serial(() async {
    final meta = await _metadata(id);
    if (meta['confirmed'] == true) return;
    // Read/validate the durable copy before asking the server to destroy.
    await _document(await _file(id, 'in'), meta, 'in');
    try {
      await _owner(meta, 'recipientStudentId');
      await _request('confirm', _address(meta), _epoch());
    } on FriendScheduleTransferException catch (error) {
      // Already expired/revoked is equally safe for an existing local copy.
      if (error.code != 'share_unavailable') rethrow;
    }
    meta['confirmed'] = true;
    meta.remove('expiresAt');
    await _saveMeta(id, meta);
  });

  Future<void> finishImport(String id) => _serial(() async {
    // Keep both receipt and local copy when acknowledgement is still pending.
    if ((await _metadata(id))['confirmed'] == true) await _forget(id, 'in');
  });

  /// Explicit discard after a successful destructive acknowledgement.
  Future<void> discardReceived(String id) => _serial(() async {
    if ((await _metadata(id))['confirmed'] != true) {
      throw const FriendScheduleTransferException('service_unavailable');
    }
    await _forget(id, 'in');
  });
  Future<void> _forget(String id, String suffix) async {
    final file = await _file(id, suffix);
    if (await file.exists()) await file.delete();
    await _delete(_secretKey(id, suffix));
  }

  Future<List<File>> _files(String suffix) async {
    final root = (await _file('0' * 64, suffix)).parent;
    return root
        .list()
        .where(
          (e) =>
              e is File &&
              RegExp(
                '^[a-f0-9]{64}\\.$suffix\$',
              ).hasMatch(e.uri.pathSegments.last),
        )
        .cast<File>()
        .toList();
  }

  Future<void> _checkCapacity(String suffix) async {
    final own = await _ownStudentId();
    final field = suffix == 'in' ? 'recipientStudentId' : 'senderStudentId';
    final records = await _localRecords(suffix);
    if (records.where((record) => record.metadata[field] == own).length >= 10) {
      throw FriendScheduleTransferException(
        suffix == 'out' ? 'outbox_full' : 'inbox_full',
      );
    }
  }

  /// Leftover `<id>.<suffix>.tmp` files from an interrupted atomic write.
  /// Only stale ones are removed so a concurrent flow's write is untouched.
  Future<void> _sweepStaleTemporaries() async {
    final root = (await _file('0' * 64, 'in')).parent;
    final cutoff = _clock().subtract(const Duration(minutes: 10));
    try {
      await for (final entry in root.list()) {
        if (entry is! File || !entry.path.endsWith('.tmp')) continue;
        try {
          if ((await entry.lastModified()).isBefore(cutoff)) {
            await entry.delete();
          }
        } on FileSystemException {
          // Best effort; a locked file is retried on a later listing.
        }
      }
    } on FileSystemException {
      // A missing or unreadable transfer directory leaves nothing to sweep.
    }
  }

  Map<String, dynamic>? _parseMetadata(String value, String id, String suffix) {
    try {
      final decoded = jsonDecode(value);
      if (decoded is! Map<String, dynamic>) return null;
      final origin = decoded['origin'];
      final shareId = decoded['shareId'];
      final secret = decoded['secret'];
      final sender = decoded['senderStudentId'];
      final recipient = decoded['recipientStudentId'];
      final expires = decoded['expiresAt'];
      if (origin is! String ||
          shareId is! String ||
          !RegExp(r'^[a-f0-9]{64}$').hasMatch(shareId) ||
          sha256.convert(utf8.encode('$origin|$shareId')).toString() != id ||
          secret is! String ||
          !RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(secret) ||
          sender is! String ||
          !isStudentId(sender) ||
          recipient is! String ||
          !isStudentId(recipient) ||
          (expires != null &&
              (expires is! String || DateTime.tryParse(expires) == null))) {
        return null;
      }
      if (suffix == 'in') {
        if (decoded['confirmed'] is! bool) return null;
      } else {
        final key = decoded['key'];
        final prepared = decoded['preparedAt'];
        if (key is! String ||
            !RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(key) ||
            decoded['sourceId'] is! String ||
            prepared is! String ||
            DateTime.tryParse(prepared) == null) {
          return null;
        }
      }
      return decoded;
    } on FormatException {
      return null;
    }
  }

  Future<void> _tryForget(String id, String suffix) async {
    try {
      await _forget(id, suffix);
    } on FileSystemException {
      // A locked file is excluded from capacity and retried on the next sweep.
    }
  }

  Future<List<_LocalTransfer>> _localRecords(String suffix) async {
    await _sweepStaleTemporaries();
    // Enumerate only this service's keys. Read failures propagate before cleanup
    // so a transient secure-storage failure cannot discard a durable document.
    final prefix = '$_secretPrefix$suffix.';
    final secretKeys = await _listSecrets();
    final files = {
      for (final file in await _files(suffix))
        file.uri.pathSegments.last.split('.').first: file,
    };
    final ids = <String>{
      ...files.keys,
      for (final key in secretKeys)
        if (key.startsWith(prefix) &&
            RegExp(r'^[a-f0-9]{64}$').hasMatch(key.substring(prefix.length)))
          key.substring(prefix.length),
    };
    final result = <_LocalTransfer>[];
    final now = _clock().toUtc();
    for (final id in ids) {
      // Re-read the current value instead of acting on a stale enumeration.
      final raw = await _read(_secretKey(id, suffix));
      final meta = raw == null ? null : _parseMetadata(raw, id, suffix);
      if (meta == null) {
        await _tryForget(id, suffix);
        continue;
      }
      if (meta['origin'] != _config?.baseUrl.toString()) continue;
      final file = files[id];
      final expires =
          suffix == 'in' || meta['expiresAt'] != null
              ? DateTime.tryParse(meta['expiresAt'] as String? ?? '')
              : DateTime.parse(
                meta['preparedAt'] as String,
              ).add(const Duration(hours: 24));
      // A received document remains available locally after its server TTL.
      // A receipt without a document is retained until that original TTL so a
      // lost claim response can still be retried with the same receipt.
      if ((file == null && expires == null) ||
          (expires != null &&
              !expires.isAfter(now) &&
              (suffix == 'out' || file == null))) {
        await _tryForget(id, suffix);
        continue;
      }
      if (file == null) continue;
      try {
        final document = await _document(file, meta, suffix);
        result.add((id: id, metadata: meta, document: document));
      } on FormatException {
        await _tryForget(id, suffix);
      } on FriendScheduleTransferException {
        await _tryForget(id, suffix);
      } on FileSystemException {
        // Keep a temporarily unreadable file for a later retry.
        continue;
      }
    }
    return result;
  }

  Future<List<FriendScheduleTransferRecord>> pending() => _serial(() async {
    final records = await _localRecords('in');
    if (records.isEmpty) return [];
    final own = await _ownStudentId();
    return [
      for (final record in records)
        if (record.metadata['recipientStudentId'] == own)
          FriendScheduleTransferRecord(
            record.id,
            record.document,
            confirmed: record.metadata['confirmed'] == true,
          ),
    ];
  });

  Future<List<FriendScheduleOutgoingShare>> outgoing({String? sourceId}) =>
      _serial(() async {
        final records = await _localRecords('out');
        if (records.isEmpty) return [];
        final own = await _ownStudentId();
        return [
          for (final record in records)
            if (record.metadata['senderStudentId'] == own &&
                (sourceId == null || record.metadata['sourceId'] == sourceId))
              FriendScheduleOutgoingShare(
                record.id,
                record.metadata['recipientStudentId'] as String,
                DateTime.tryParse(
                  record.metadata['expiresAt'] as String? ?? '',
                ),
              ),
        ];
      });

  void close() {
    _closed = true;
    if (_ownsHttp) _http.close();
  }
}

typedef _LocalTransfer =
    ({
      String id,
      Map<String, dynamic> metadata,
      FriendScheduleDocument document,
    });
