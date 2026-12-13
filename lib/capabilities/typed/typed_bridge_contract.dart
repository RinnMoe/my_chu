/// Wire contract shared with the Android typed adapters.
///
/// These values mirror `moe.rinn.mychu.typed.TypedBridgeContract`. They are
/// fixed strings on purpose: a failure crossing the bridge never carries device
/// values, exception text or a stack trace, and `details` is always empty.
abstract final class TypedBridgeContract {
  /// Wire version both sides must agree on.
  static const int protocolVersion = 1;

  /// The engine that issued the request is no longer the active binding.
  static const String codeEngineDetached = 'TYPED_ENGINE_DETACHED';

  /// The caller speaks a different wire contract than the installed build.
  static const String codeProtocolMismatch = 'TYPED_PROTOCOL_MISMATCH';

  /// The host exceeded its processing budget for one profile read.
  static const String codeProfileTimeout = 'TYPED_PROFILE_TIMEOUT';

  /// The read was abandoned before the host produced a result.
  static const String codeProfileCancelled = 'TYPED_PROFILE_CANCELLED';

  /// The host could not read a profile and redacted the cause.
  static const String codeProfileUnavailable = 'TYPED_PROFILE_UNAVAILABLE';

  /// Every process-wide profile read slot was occupied when the request arrived.
  ///
  /// A business outcome, not a transport failure: the typed channel answered, so
  /// this must never trigger a legacy fallback.
  static const String codeProfileBusy = 'TYPED_PROFILE_BUSY';

  /// A second read reused a request id that is still in flight.
  static const String codeProfileDuplicate = 'TYPED_PROFILE_DUPLICATE_REQUEST';

  /// A CMP hybrid route is already open in this process.
  static const String codeCmpNavBusy = 'CMP_NAV_BUSY';

  /// A second CMP navigation call reused an active request id.
  static const String codeCmpNavDuplicate = 'CMP_NAV_DUPLICATE_REQUEST';

  /// Dart cancelled an in-flight CMP route wait.
  static const String codeCmpNavCancelled = 'CMP_NAV_CANCELLED';

  /// The Android host failed to start the CMP Activity.
  static const String codeCmpNavLaunchFailed = 'CMP_NAV_LAUNCH_FAILED';

  /// The caller passed invalid CMP route parameters.
  static const String codeCmpNavInvalidRequest = 'CMP_NAV_INVALID_REQUEST';

  /// Pigeon's own code for "no handler registered on this channel".
  static const String codeChannelError = 'channel-error';

  /// Codes that mean the typed transport itself is unusable.
  ///
  /// Only these justify falling back to the legacy method channel: the typed
  /// adapter is absent (`channel-error`, i.e. a build without it or an older
  /// native side) or it explicitly rejected our protocol version. Timeouts,
  /// cancellations, a busy admission gate and native read failures are business
  /// outcomes and keep the legacy semantics instead.
  static bool isTransportUnavailable(String? code) =>
      code == codeChannelError || code == codeProtocolMismatch;
}
