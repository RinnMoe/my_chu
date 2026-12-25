import 'package:flutter/services.dart';

import '../typed/chaoxing_session.g.dart';

/// Default-off compile-time gate for the isolated RIN-104 ChaoxingSession KMP
/// client. Must remain `false` until cutover is separately approved.
const bool kEnableKmpChaoxingSession = false;

/// Default-off, lean typed Dart client for the isolated RIN-104
/// ChaoxingSession Pigeon bridge. Zero channel calls when disabled.
class ChaoxingSessionKmpClient {
  ChaoxingSessionKmpClient({
    ChaoxingSessionHostApi? api,
    this.enabled = kEnableKmpChaoxingSession,
  }) : _api = api;

  static const int protocolVersion = 1;

  final ChaoxingSessionHostApi? _api;
  final bool enabled;
  int _requestSeq = 0;

  ChaoxingSessionHostApi get _hostApi => _api ?? ChaoxingSessionHostApi();

  Future<ChaoxingStatusSummaryDto> getGateStatus() async {
    if (!enabled) {
      return ChaoxingStatusSummaryDto(
        enabled: false,
        privacyBlocked: false,
        readOperationCount: 0,
        webViewPageCount: 0,
      );
    }
    try {
      return await _hostApi.getGateStatus();
    } on MissingPluginException {
      return ChaoxingStatusSummaryDto(
        enabled: false,
        privacyBlocked: false,
        readOperationCount: 0,
        webViewPageCount: 0,
      );
    } on PlatformException {
      throw StateError('CHAOXING_HOST_ERROR');
    }
  }

  Future<ChaoxingTypedReadSummaryDto> executeTypedRead({
    required ChaoxingReadKindDto readKind,
    String? argument,
  }) async {
    if (!enabled) {
      return ChaoxingTypedReadSummaryDto(
        status: ChaoxingSessionStatusDto.disabled,
        code: 'CHAOXING_SESSION_DISABLED',
        readKind: readKind,
        hasNextPage: false,
      );
    }
    final requestId = ++_requestSeq;
    try {
      return await _hostApi.executeTypedRead(
        requestId,
        protocolVersion,
        readKind,
        argument,
      );
    } on PlatformException catch (error) {
      return ChaoxingTypedReadSummaryDto(
        status: ChaoxingSessionStatusDto.failed,
        code: _sanitizeCode(error.code),
        readKind: readKind,
        hasNextPage: false,
      );
    }
  }

  Future<ChaoxingTypedReadSummaryDto> executeTypedWrite({
    required ChaoxingReadKindDto readKind,
  }) async {
    if (!enabled) {
      return ChaoxingTypedReadSummaryDto(
        status: ChaoxingSessionStatusDto.disabled,
        code: 'CHAOXING_SESSION_DISABLED',
        readKind: readKind,
        hasNextPage: false,
      );
    }
    final requestId = ++_requestSeq;
    try {
      return await _hostApi.executeTypedWrite(
        requestId,
        protocolVersion,
        readKind,
      );
    } on PlatformException catch (error) {
      return ChaoxingTypedReadSummaryDto(
        status: ChaoxingSessionStatusDto.failed,
        code: _sanitizeCode(error.code),
        readKind: readKind,
        hasNextPage: false,
      );
    }
  }

  Future<ChaoxingWebViewLeaseDto> acquireWebViewLease({
    required ChaoxingWebViewPageDto page,
    String? noticeId,
  }) async {
    if (!enabled) {
      return ChaoxingWebViewLeaseDto(
        status: ChaoxingSessionStatusDto.disabled,
        code: 'CHAOXING_SESSION_DISABLED',
        page: page,
      );
    }
    final requestId = ++_requestSeq;
    try {
      return await _hostApi.acquireWebViewLease(
        requestId,
        protocolVersion,
        page,
        noticeId,
      );
    } on PlatformException catch (error) {
      return ChaoxingWebViewLeaseDto(
        status: ChaoxingSessionStatusDto.failed,
        code: _sanitizeCode(error.code),
        page: page,
      );
    }
  }

  Future<ChaoxingWebViewLeaseDto> revokeWebViewLease({
    required String leaseHandle,
    required ChaoxingWebViewPageDto page,
  }) async {
    if (!enabled) {
      return ChaoxingWebViewLeaseDto(
        status: ChaoxingSessionStatusDto.disabled,
        code: 'CHAOXING_SESSION_DISABLED',
        page: page,
      );
    }
    if (leaseHandle.trim().isEmpty) {
      return ChaoxingWebViewLeaseDto(
        status: ChaoxingSessionStatusDto.invalidRequest,
        code: 'INVALID_REQUEST',
        page: page,
      );
    }
    final requestId = ++_requestSeq;
    try {
      return await _hostApi.revokeWebViewLease(
        requestId,
        protocolVersion,
        leaseHandle,
        page,
      );
    } on PlatformException catch (error) {
      return ChaoxingWebViewLeaseDto(
        status: ChaoxingSessionStatusDto.failed,
        code: _sanitizeCode(error.code),
        page: page,
      );
    }
  }

  String _sanitizeCode(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return 'PLATFORM_ERROR';
    final safe = RegExp(r'^[A-Z0-9_]{1,64}$');
    return safe.hasMatch(trimmed) ? trimmed : 'PLATFORM_ERROR';
  }
}
