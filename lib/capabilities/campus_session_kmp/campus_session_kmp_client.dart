import 'package:flutter/services.dart';

import '../typed/campus_session.g.dart';

/// Default-off compile-time gate for the isolated RIN-33 CampusSession KMP
/// client. Must remain `false` until S4/production cutover is separately
/// approved and verified on real Android devices.
const bool kEnableKmpCampusSession = false;

/// Default-off, provider-bound typed Dart client for the isolated RIN-33
/// CampusSession Pigeon bridge.
///
/// Security boundary: exposes NO raw HTTP, URL, header, body, Cookie, Token,
/// password, providerId override, JS execution, or raw platform exception text.
/// Not imported or registered by `lib/main.dart` or production code.
class CampusSessionKmpClient {
  CampusSessionKmpClient({
    CampusSessionHostApi? api,
    this.enabled = kEnableKmpCampusSession,
  }) : _api = api;

  static const int protocolVersion = 1;

  final CampusSessionHostApi? _api;
  final bool enabled;
  int _requestSeq = 0;

  CampusSessionHostApi get _hostApi => _api ?? CampusSessionHostApi();

  Future<CampusAvailabilitySummaryDto> getGateStatus() async {
    if (!enabled) {
      return CampusAvailabilitySummaryDto(
        enabled: false,
        totalServices: 0,
        typedServiceCount: 0,
        webViewServiceCount: 0,
        rootOnlyServiceCount: 0,
        unavailableServiceCount: 0,
      );
    }
    try {
      return await _hostApi.getGateStatus();
    } on PlatformException {
      return CampusAvailabilitySummaryDto(
        enabled: false,
        totalServices: 0,
        typedServiceCount: 0,
        webViewServiceCount: 0,
        rootOnlyServiceCount: 0,
        unavailableServiceCount: 0,
      );
    }
  }

  Future<CampusTypedReadResultDto> executeTypedRead({
    required String bindingLeaseId,
    required String operationId,
  }) async {
    if (!enabled) {
      return _disabledRead(operationId);
    }
    if (bindingLeaseId.trim().isEmpty || operationId.trim().isEmpty) {
      return CampusTypedReadResultDto(
        status: CampusSessionStatusDto.invalidRequest,
        code: 'INVALID_REQUEST',
        operationId: operationId,
        payloadKind: CampusReadPayloadKindDto.none,
      );
    }
    final requestId = ++_requestSeq;
    try {
      return await _hostApi.executeTypedRead(
        requestId,
        protocolVersion,
        bindingLeaseId,
        operationId,
      );
    } on PlatformException catch (error) {
      return CampusTypedReadResultDto(
        status: _mapPlatformCode(error.code),
        code: _sanitizeCode(error.code),
        operationId: operationId,
        payloadKind: CampusReadPayloadKindDto.none,
      );
    }
  }

  Future<CampusTypedReadResultDto> executeTypedWrite({
    required String bindingLeaseId,
    required String operationId,
  }) async {
    if (!enabled) {
      return _disabledRead(operationId);
    }
    if (bindingLeaseId.trim().isEmpty || operationId.trim().isEmpty) {
      return CampusTypedReadResultDto(
        status: CampusSessionStatusDto.invalidRequest,
        code: 'INVALID_REQUEST',
        operationId: operationId,
        payloadKind: CampusReadPayloadKindDto.none,
      );
    }
    final requestId = ++_requestSeq;
    try {
      return await _hostApi.executeTypedWrite(
        requestId,
        protocolVersion,
        bindingLeaseId,
        operationId,
      );
    } on PlatformException catch (error) {
      return CampusTypedReadResultDto(
        status: _mapPlatformCode(error.code),
        code: _sanitizeCode(error.code),
        operationId: operationId,
        payloadKind: CampusReadPayloadKindDto.none,
      );
    }
  }

  Future<CampusWebViewLeaseDto> acquireWebViewLease({
    required String bindingLeaseId,
    required CampusWebViewServiceDto service,
  }) async {
    if (!enabled) {
      return _disabledLease(service);
    }
    if (bindingLeaseId.trim().isEmpty) {
      return CampusWebViewLeaseDto(
        status: CampusSessionStatusDto.invalidRequest,
        code: 'INVALID_REQUEST',
        service: service,
      );
    }
    final requestId = ++_requestSeq;
    try {
      return await _hostApi.acquireWebViewLease(
        requestId,
        protocolVersion,
        bindingLeaseId,
        service,
      );
    } on PlatformException catch (error) {
      return CampusWebViewLeaseDto(
        status: _mapPlatformCode(error.code),
        code: _sanitizeCode(error.code),
        service: service,
      );
    }
  }

  Future<CampusWebViewLeaseDto> revokeWebViewLease({
    required String leaseHandle,
    required CampusWebViewServiceDto service,
  }) async {
    if (!enabled) {
      return _disabledLease(service);
    }
    if (leaseHandle.trim().isEmpty) {
      return CampusWebViewLeaseDto(
        status: CampusSessionStatusDto.invalidRequest,
        code: 'INVALID_REQUEST',
        service: service,
      );
    }
    final requestId = ++_requestSeq;
    try {
      return await _hostApi.revokeWebViewLease(
        requestId,
        protocolVersion,
        leaseHandle,
        service,
      );
    } on PlatformException catch (error) {
      return CampusWebViewLeaseDto(
        status: _mapPlatformCode(error.code),
        code: _sanitizeCode(error.code),
        service: service,
      );
    }
  }

  Future<void> cancelRequest(int requestId) async {
    if (!enabled || requestId <= 0) return;
    try {
      await _hostApi.cancelRequest(requestId);
    } on PlatformException {
      // Closed no-op; never leak raw platform exception text.
    }
  }

  CampusTypedReadResultDto _disabledRead(String operationId) =>
      CampusTypedReadResultDto(
        status: CampusSessionStatusDto.disabled,
        code: 'CAMPUS_SESSION_DISABLED',
        operationId: operationId,
        payloadKind: CampusReadPayloadKindDto.none,
      );

  CampusWebViewLeaseDto _disabledLease(CampusWebViewServiceDto service) =>
      CampusWebViewLeaseDto(
        status: CampusSessionStatusDto.disabled,
        code: 'CAMPUS_SESSION_DISABLED',
        service: service,
      );

  CampusSessionStatusDto _mapPlatformCode(String code) {
    if (code == 'channel-error') return CampusSessionStatusDto.unavailable;
    return CampusSessionStatusDto.failed;
  }

  String _sanitizeCode(String code) {
    if (code == 'channel-error') return 'CHANNEL_UNAVAILABLE';
    return 'PLATFORM_ERROR';
  }
}
