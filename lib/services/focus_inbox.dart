import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'logging/logger.dart';
import 'temporal_change_service.dart';

/// 每个来源提供自己的完整快照。权限、账号或内容变化时通过 revision 通知收件箱。
abstract interface class FocusSource {
  String get id;
  String get label;
  Listenable get revision;
  Future<FocusBatch> load({required bool force});
}

enum FocusStatus { ready, disabled, failed }

typedef FocusBatch = ({FocusStatus status, List<FocusMessage> items});

@immutable
class FocusMessage {
  const FocusMessage({
    required this.id,
    required this.title,
    required this.content,
    this.publishedAt,
    this.expiresAt,
  });
  final String id;
  final String title;
  final String content;
  final DateTime? publishedAt;
  final DateTime? expiresAt;
}

typedef FocusEntry = ({FocusSource source, FocusMessage message});

/// 来源各自刷新、去重和保存已读 ID。正文只保存在内存中。
class FocusInbox extends ChangeNotifier {
  FocusInbox(Iterable<FocusSource> sources, {DateTime Function()? clock})
    : sources = List.unmodifiable(sources),
      _clock = clock ?? DateTime.now {
    assert(this.sources.map((s) => s.id).toSet().length == this.sources.length);
    TemporalChangeService.revision.addListener(_merge);
    for (final source in this.sources) {
      void reset() {
        _batches.remove(source);
        _merge();
        unawaited(_load(source, force: true));
      }

      _listeners[source] = reset;
      source.revision.addListener(reset);
    }
  }

  final List<FocusSource> sources;
  final DateTime Function() _clock;
  final _listeners = <FocusSource, VoidCallback>{};
  final _requests = <FocusSource, Object>{};
  final _batches = <FocusSource, FocusBatch>{};
  final _read = <FocusSource, Set<String>>{};
  Timer? _expiry;
  List<FocusEntry> _items = const [];
  List<FocusEntry> get items => _items;
  FocusStatus? statusOf(FocusSource source) => _batches[source]?.status;
  bool isRead(FocusEntry item) =>
      _read[item.source]?.contains(item.message.id) ?? false;
  int get unread => items.where((item) => !isRead(item)).length;
  String _key(FocusSource source) => '${source.id}.read.v1';

  Future<void> refresh({bool force = false}) async {
    await Future.wait([
      for (final source in sources) _load(source, force: force),
    ]);
  }

  Future<void> _load(FocusSource source, {required bool force}) async {
    final request = Object();
    _requests[source] = request;
    try {
      final batch = await source.load(force: force);
      if (_requests[source] != request) return;
      if (batch.items.isNotEmpty && !_read.containsKey(source)) {
        final prefs = await SharedPreferences.getInstance();
        if (_requests[source] != request) return;
        _read[source] = prefs.getStringList(_key(source))?.toSet() ?? {};
      }
      _batches[source] = (
        status: batch.status,
        items: switch (batch.status) {
          FocusStatus.ready => batch.items,
          FocusStatus.disabled => const <FocusMessage>[],
          FocusStatus.failed =>
            _batches[source]?.items ?? const <FocusMessage>[],
        },
      );
    } catch (error, stack) {
      if (_requests[source] != request) return;
      AppLogger.error(error, stackTrace: stack, context: '加载焦点消息失败');
      _batches[source] = (
        status: FocusStatus.failed,
        items: _batches[source]?.items ?? const <FocusMessage>[],
      );
    }
    _merge();
  }

  void _merge() {
    _expiry?.cancel();
    final now = _clock();
    DateTime? next;
    final entries = <FocusEntry>[];
    for (final source in sources) {
      final seen = <String>{};
      for (final message in _batches[source]?.items ?? const <FocusMessage>[]) {
        final end = message.expiresAt;
        if (end != null && !end.isAfter(now)) continue;
        if (!seen.add(message.id)) continue;
        if (end != null && (next == null || end.isBefore(next))) next = end;
        entries.add((source: source, message: message));
      }
    }
    entries.sort((a, b) {
      final left = a.message.publishedAt;
      final right = b.message.publishedAt;
      if (left == null && right != null) return 1;
      if (right == null && left != null) return -1;
      final time = right?.compareTo(left!) ?? 0;
      if (time != 0) return time;
      final source = a.source.id.compareTo(b.source.id);
      return source != 0 ? source : a.message.id.compareTo(b.message.id);
    });
    _items = List.unmodifiable(entries);
    if (next != null) _expiry = Timer(next.difference(now), _merge);
    notifyListeners();
  }

  Future<void> markRead(
    Iterable<FocusEntry> entries, {
    bool read = true,
  }) async {
    final dirty = <FocusSource>{};
    for (final entry in entries) {
      final ids = _read[entry.source];
      if (ids == null) continue;
      if (read ? ids.add(entry.message.id) : ids.remove(entry.message.id)) {
        dirty.add(entry.source);
      }
    }
    if (dirty.isEmpty) return;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      for (final source in dirty) {
        if (!await prefs.setStringList(_key(source), _read[source]!.toList())) {
          throw StateError('无法保存阅读状态');
        }
      }
    } catch (error, stack) {
      AppLogger.error(error, stackTrace: stack, context: '保存焦点阅读状态失败');
    }
  }

  @override
  void dispose() {
    TemporalChangeService.revision.removeListener(_merge);
    _requests.clear();
    _listeners.forEach(
      (source, listener) => source.revision.removeListener(listener),
    );
    _expiry?.cancel();
    super.dispose();
  }
}
