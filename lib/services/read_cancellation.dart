import 'dart:async';

/// One caller's read lifetime. Never attach it to a shared session or cache fill.
class ReadCancellation {
  ReadCancellation([this._valid]);
  final bool Function()? _valid;
  final _cancelled = Completer<void>();
  Future<void> get whenCancelled => _cancelled.future;
  bool get isCancelled {
    if (!_cancelled.isCompleted && _valid?.call() == false) cancel();
    return _cancelled.isCompleted;
  }

  void cancel() {
    if (!_cancelled.isCompleted) _cancelled.complete();
  }

  /// Cancel a stalled body subscription even when no more chunks arrive.
  Stream<T> bind<T>(Stream<T> stream) async* {
    final iterator = StreamIterator(stream);
    var reading = true;
    whenCancelled.then((_) async {
      if (reading) await iterator.cancel();
    }).ignore();
    try {
      while (await iterator.moveNext()) {
        check();
        yield iterator.current;
      }
      check();
    } finally {
      reading = false;
      await iterator.cancel();
    }
  }

  void check() {
    if (isCancelled) throw const ReadCancelled();
  }

  /// Resolves with [future] or throws [ReadCancelled] immediately when this
  /// token cancels. Does not cancel [future], so shared work can continue for
  /// other callers while late errors on [future] are absorbed for this waiter.
  Future<T> race<T>(Future<T> future) {
    check();
    final completer = Completer<T>();
    future.then(
      (value) {
        if (!completer.isCompleted) completer.complete(value);
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!completer.isCompleted) completer.completeError(error, stackTrace);
      },
    );
    whenCancelled.then((_) {
      if (!completer.isCompleted) {
        completer.completeError(const ReadCancelled(), StackTrace.current);
      }
    }).ignore();
    return completer.future;
  }

  /// Waits for [duration] or aborts immediately with [ReadCancelled].
  Future<void> delay(Duration duration) async {
    check();
    if (duration <= Duration.zero) return;
    final completer = Completer<void>();
    late final Timer timer;
    timer = Timer(duration, () {
      if (!completer.isCompleted) completer.complete();
    });
    whenCancelled.then((_) {
      timer.cancel();
      if (!completer.isCompleted) {
        completer.completeError(const ReadCancelled(), StackTrace.current);
      }
    }).ignore();
    try {
      await completer.future;
    } finally {
      timer.cancel();
    }
    check();
  }
}

class ReadCancelled implements Exception {
  const ReadCancelled();
}

/// Caller attachment returned by [FlightCancellation.attach].
class FlightAttachment {
  FlightAttachment._(this._caller);
  final ReadCancellation? _caller;

  Future<T> awaitResult<T>(Future<T> future) async {
    final caller = _caller;
    if (caller == null) return await future;
    final result = await caller.race(future);
    caller.check();
    return result;
  }
}

/// Coordinates cancellation across a shared single-flight operation.
///
/// Uncancellable callers ([attach] with `null`) keep the shared flight alive
/// even if cancellable callers depart. Only when every attached caller has
/// cancelled (and no uncancellable caller remains) does [token] cancel.
class FlightCancellation {
  FlightCancellation({void Function()? onCancel}) : _onCancel = onCancel;

  final void Function()? _onCancel;
  late final ReadCancellation token = ReadCancellation(_hasLiveCaller);
  int _uncancellableCount = 0;
  final List<ReadCancellation> _cancellableCallers = [];
  bool _hasEverAttached = false;
  bool _completed = false;
  bool _cancelNotified = false;

  bool get isCancelled => token.isCancelled;

  bool _hasLiveCaller() {
    if (!_hasEverAttached || _completed || _uncancellableCount > 0) {
      return true;
    }
    _cancellableCallers.removeWhere((caller) => caller.isCancelled);
    if (_cancellableCallers.isNotEmpty) return true;
    _notifyCancelled();
    return false;
  }

  void _notifyCancelled() {
    if (_cancelNotified) return;
    _cancelNotified = true;
    _onCancel?.call();
  }

  void _cancelFlight() {
    token.cancel();
    _notifyCancelled();
  }

  FlightAttachment attach(ReadCancellation? caller) {
    if (caller == null) {
      _hasEverAttached = true;
      _uncancellableCount++;
      return FlightAttachment._(null);
    }
    caller.check();
    _hasEverAttached = true;
    _cancellableCallers.add(caller);
    caller.whenCancelled.then((_) {
      _cancellableCallers.remove(caller);
      if (!_completed &&
          _uncancellableCount == 0 &&
          _cancellableCallers.every((c) => c.isCancelled)) {
        _cancellableCallers.clear();
        _cancelFlight();
      }
    }).ignore();
    return FlightAttachment._(caller);
  }

  Future<T> join<T>(ReadCancellation? caller, Future<T> future) =>
      attach(caller).awaitResult(future);

  void complete() {
    _completed = true;
    _cancellableCallers.clear();
  }
}
