import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

enum YuiAccess {
  ask('每次询问'),
  once('仅本次'),
  allow('允许'),
  deny('拒绝');

  const YuiAccess(this.label);
  final String label;
}

class YuiPermissions {
  YuiPermissions(String owner)
    : _prefix = 'mychu.yui.access.v1.${sha256.convert(utf8.encode(owner))}.';
  final String _prefix;

  // SharedPreferences exposes writes in memory before the platform confirms
  // them. Serialize reads too, so another page cannot use a provisional grant.
  static Future<void>? _tail;
  static final _changes = <String, ValueNotifier<int>>{};
  ValueNotifier<int> changes(String scope) =>
      _changes.putIfAbsent('$_prefix$scope', () => ValueNotifier(0));

  static Future<T> _serial<T>(
    Future<T> Function(SharedPreferences) action,
  ) async {
    final previous = _tail;
    final done = Completer<void>();
    _tail = done.future;
    try {
      if (previous != null) await previous;
      return await action(await SharedPreferences.getInstance());
    } finally {
      if (identical(_tail, done.future)) _tail = null;
      done.complete();
    }
  }

  Future<YuiAccess> read(String scope) => _serial(
    (prefs) async =>
        prefs.getBool('$_prefix$scope') == true
            ? YuiAccess.allow
            : YuiAccess.ask,
  );

  Future<void> save(String scope, YuiAccess choice) async {
    if (choice == YuiAccess.once || choice == YuiAccess.deny) return;
    changes(scope).value++;
    await _serial((prefs) => _write(prefs, scope, choice == YuiAccess.allow));
  }

  /// Only commit after successful execution. A cancellation during the
  /// platform write rolls back our own change before releasing the queue.
  Future<bool> grant(String scope, bool Function() active) =>
      _serial((prefs) async {
        if (!active()) return false;
        if (prefs.getBool('$_prefix$scope') == true) return true;
        await _write(prefs, scope, true);
        if (active()) return true;
        await _write(prefs, scope, false);
        return false;
      });

  Future<void> _write(SharedPreferences prefs, String scope, bool allow) async {
    final key = '$_prefix$scope';
    try {
      final ok =
          allow ? await prefs.setBool(key, true) : await prefs.remove(key);
      if (!ok) throw StateError('Yui permission not saved');
    } catch (_) {
      await prefs.reload();
      rethrow;
    }
  }
}
