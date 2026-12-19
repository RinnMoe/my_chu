// RIN-26 / M1.2: typed Flutter <-> Kotlin bridge schema.
//
// This file is the single source of truth for the typed bridge between Dart and
// Android. Both generated outputs come from this one schema with one command:
//
//   python tool/generate_typed_bridge.py
//
// That wrapper runs Pigeon and then rewrites exactly the two generated files with
// LF endings and no trailing spaces, which Pigeon 30.0.4 cannot produce itself
// and this repository rejects.
//
// Do not hand-write the generated files:
//   lib/capabilities/typed/typed_bridge.g.dart
//   android/app/src/main/kotlin/moe/rinn/mychu/typed/TypedBridge.g.kt
//
// Scope is deliberately minimal. The bridge never carries credentials, HTTP
// payloads, arbitrary command strings, or exception text. DTOs carry sanitized
// device profile fields, temporal events, and public-holiday query results.

@ConfigurePigeon(
  PigeonOptions(
    dartOut: 'lib/capabilities/typed/typed_bridge.g.dart',
    dartOptions: DartOptions(),
    kotlinOut:
        'android/app/src/main/kotlin/moe/rinn/mychu/typed/TypedBridge.g.kt',
    kotlinOptions: KotlinOptions(
      package: 'moe.rinn.mychu.typed',
      fileSpecificClassNameComponent: 'TypedBridge',
    ),
    dartPackageName: 'mychu',
  ),
)
library;

import 'package:pigeon/pigeon.dart';

/// Read-only Android device profile as already sanitized by the host adapter.
///
/// The six fields mirror [AndroidDeviceProfile] and reuse the existing
/// `DeviceCompat` extraction and cleansing rules. Every field is optional on the
/// wire so a partially readable device still crosses the bridge; Dart applies
/// the same per-field fail-closed normalization it applies to the legacy
/// channel and never trusts the native text.
class DeviceProfileDto {
  String? brandName;
  String? marketName;
  String? osName;
  String? osVersionName;
  int? osMajorVersion;
  int? androidSdkInt;
}

/// Closed set of temporal changes the host can observe.
///
/// A native broadcast maps to exactly one value, so a Dart listener can
/// distinguish a date rollover from a timezone change without parsing intent
/// actions or free-form strings.
enum TemporalChangeKind { dateChanged, timeChanged, timezoneChanged }

/// Dart -> Kotlin: read-only device compatibility query.
///
/// Every call carries a client-generated `requestId` so the host can bound the
/// work per engine and per request, and so [cancelProfile] can target exactly
/// one outstanding read instead of a whole engine generation.
@HostApi()
abstract class DeviceCompatibilityHostApi {
  /// Returns the sanitized profile, or `null` when the host cannot read one.
  ///
  /// Asynchronous because the host reads `DeviceCompat` on a worker thread.
  /// [protocolVersion] lets the host reject a caller it cannot serve, so a
  /// version mismatch has a real native exit (`TYPED_PROTOCOL_MISMATCH`) instead
  /// of a code only Dart would recognise.
  @asyncCallback
  DeviceProfileDto? getProfile(int requestId, int protocolVersion);

  /// Abandons one outstanding [getProfile] read.
  ///
  /// Cancellation stops the wait and discards a late result; it does not
  /// interrupt the underlying synchronous `DeviceCompat` call, which is not
  /// interruptible.
  void cancelProfile(int requestId);
}

/// Dart -> Kotlin: typed temporal-change subscription handshake.
///
/// [subscribe] is the only way to bind [TemporalChangeFlutterApi]. Until it is
/// acknowledged, the host keeps dispatching over the legacy method channel so
/// an event is never lost and never delivered twice.
@HostApi()
abstract class TemporalBridgeHostApi {
  /// Binds the typed callback for this engine and reports whether this build
  /// speaks [protocolVersion]. A `false` answer means the caller must keep the
  /// legacy channel.
  bool subscribe(int protocolVersion);
}

/// Kotlin -> Dart: one typed temporal-change notification.
@FlutterApi()
abstract class TemporalChangeFlutterApi {
  /// Delivers exactly one change kind per observed native broadcast.
  ///
  /// Callback form (`@asyncCallback`) rather than `suspend`: the host can send on
  /// the main thread with a stateless completion callback, so no continuation is
  /// retained and nothing captures the engine, the binding or the channel.
  @asyncCallback
  void onTemporalChange(TemporalChangeKind kind);
}

enum PublicHolidayStatusDto { available, empty, unavailable }

enum PublicHolidaySourceDto { remote, cached, bundled, unavailable }

enum PublicHolidayOriginDto { remote, cached, bundled, mixed, unavailable }

enum PublicHolidayQueryDto { online, force, offline }

class PublicHolidayDayDto {
  late String date;
  late String name;
  late bool isOffDay;
  late int sourceYear;
}

class PublicHolidayYearDto {
  late int sourceYear;
  late List<String> papers;
  late List<PublicHolidayDayDto> days;
  late PublicHolidayStatusDto status;
  late PublicHolidaySourceDto source;
  String? sourceUrl;
  int? fetchedAtMicros;
}

class PublicHolidayRangeDto {
  late List<PublicHolidayYearDto> years;
  late List<PublicHolidayDayDto> days;
  late PublicHolidayOriginDto origin;
  int? latestFetchedAtMicros;
}

@HostApi()
abstract class PublicHolidayHostApi {
  int subscribe(int protocolVersion);

  void updateAuthorization(int sequence, bool allowed);

  @asyncCallback
  PublicHolidayRangeDto loadRange(
    int requestId,
    String startDate,
    String endDate,
    PublicHolidayQueryDto query,
  );

  void cancelRange(int requestId);
}

@FlutterApi()
abstract class PublicHolidayFlutterApi {
  @asyncCallback
  void onPublicHolidayRevision(int revision);
}

/// Finite result of the Debug-only campus-weather KMP pilot. No raw URL,
/// coordinates, response body, exception text or stack crosses the bridge.
enum WeatherResultCodeDto {
  ok,
  timeout,
  connection,
  tls,
  httpAuthentication,
  httpNotFound,
  httpRateLimited,
  httpClient,
  httpServer,
  malformedResponse,
  cancelled,
  invalidRequest,
  authorizationRequired,
  unavailable,
}

/// Campus center resolved by the trusted Dart host from the existing dynamic
/// MapReleaseCoordinator/CampusSettingsService registry. The bridge never
/// accepts an arbitrary URL or device location; coordinates stay native.
class WeatherCampusAuthorizationDto {
  late String campusId;
  late String registryReleaseId;
  late double latitude;
  late double longitude;
}

class WeatherReadingDto {
  late WeatherResultCodeDto code;
  double? temperatureC;
  int? weatherCode;
  int? httpStatus;
}

/// Dart -> Kotlin: finite authorization and single-flight campus weather reads.
@HostApi()
abstract class WeatherHostApi {
  @asyncCallback
  bool updateAuthorization(
    int sequence,
    int protocolVersion,
    WeatherCampusAuthorizationDto? authorization,
  );

  @asyncCallback
  WeatherReadingDto loadWeather(
    int requestId,
    int protocolVersion,
    String campusId,
    bool force,
  );

  void cancelWeather(int requestId);
}

/// Closed set of routes hosted by `:shared-ui` inside the Android CMP host.
enum CmpRouteId { openSource }

/// Effective Material 3 color palette resolved by the Flutter host.
class CmpThemeSnapshotDto {
  late bool isDark;
  late bool pureBlackDark;
  late int primary;
  late int onPrimary;
  late int primaryContainer;
  late int onPrimaryContainer;
  late int secondary;
  late int onSecondary;
  late int secondaryContainer;
  late int onSecondaryContainer;
  late int tertiary;
  late int onTertiary;
  late int tertiaryContainer;
  late int onTertiaryContainer;
  late int error;
  late int onError;
  late int errorContainer;
  late int onErrorContainer;
  late int surface;
  late int onSurface;
  late int surfaceVariant;
  late int onSurfaceVariant;
  late int surfaceDim;
  late int surfaceBright;
  late int surfaceContainerLowest;
  late int surfaceContainerLow;
  late int surfaceContainer;
  late int surfaceContainerHigh;
  late int surfaceContainerHighest;
  late int outline;
  late int outlineVariant;
  late int inverseSurface;
  late int inverseOnSurface;
  late int inversePrimary;
  late int scrim;
}

class CmpOpenRouteRequestDto {
  late int requestId;
  late int protocolVersion;
  late CmpRouteId route;
  late CmpThemeSnapshotDto theme;
}

enum CmpRouteOutcome {
  dismissed,
  openExternalUrl,
  openThirdPartyLicenses,
  cancelled,
}

class CmpRouteResultDto {
  late int requestId;
  late CmpRouteOutcome outcome;
  String? url;
}

/// Dart -> Kotlin: finite typed hybrid navigation bridge for CMP routes.
@HostApi()
abstract class CmpNavigationHostApi {
  @asyncCallback
  CmpRouteResultDto openRoute(CmpOpenRouteRequestDto request);

  void cancelRoute(int requestId);
}

/// Debug-only isolated CourseRecordStore pilot status. No exception text or
/// note contents are carried by failures.
enum CourseRecordPilotStatusDto {
  ok,
  committed,
  notCommitted,
  outcomeUnknown,
  scopeUnavailable,
  scopeRevoked,
  storageCorrupt,
  unsupportedSchema,
  conflict,
  invalidRequest,
}

class CourseRecordPilotNoteDto {
  late String id;
  late String courseKey;
  late String dayKey;
  late String text;
  late int createdAtUtcMicros;
  String? legacyCreatedAtText;
  late List<String> tags;
  String? lessonId;
  int? positionMs;
}

class CourseRecordPilotScopeDto {
  late String leaseId;
  late int scopeGeneration;
  late String accountHash;
}

class CourseRecordPilotReadResultDto {
  late CourseRecordPilotStatusDto status;
  String? code;
  int? revision;
  late List<CourseRecordPilotNoteDto> notes;
}

class CourseRecordPilotWriteResultDto {
  late CourseRecordPilotStatusDto status;
  String? code;
  int? revision;
  String? operationId;
  int? migratedCount;
  int? rejectedCount;
}

/// Dart -> Kotlin: Debug opt-in, synthetic-account-only CourseRecordStore
/// pilot. The lease id is bound when the business call starts and is verified
/// at request receipt and commit; callers never pass account keys to CRUD.
@HostApi()
abstract class CourseRecordPilotHostApi {
  @asyncCallback
  CourseRecordPilotScopeDto? grantPilotScope(
    int requestId,
    int protocolVersion,
    String? syntheticAccountKey,
  );

  @asyncCallback
  bool revokePilotScope(int requestId, int protocolVersion);

  @asyncCallback
  CourseRecordPilotReadResultDto listNotes(
    int requestId,
    int protocolVersion,
    String leaseId,
  );

  @asyncCallback
  CourseRecordPilotWriteResultDto saveNote(
    int requestId,
    int protocolVersion,
    String leaseId,
    String operationId,
    bool retryOfUnknown,
    int? expectedRevision,
    CourseRecordPilotNoteDto note,
  );

  @asyncCallback
  CourseRecordPilotWriteResultDto moveNote(
    int requestId,
    int protocolVersion,
    String leaseId,
    String operationId,
    bool retryOfUnknown,
    int? expectedRevision,
    String noteId,
    String courseKey,
    String dayKey,
  );

  @asyncCallback
  CourseRecordPilotWriteResultDto deleteNote(
    int requestId,
    int protocolVersion,
    String leaseId,
    String operationId,
    bool retryOfUnknown,
    int? expectedRevision,
    String noteId,
  );

  @asyncCallback
  CourseRecordPilotWriteResultDto importLegacySynthetic(
    int requestId,
    int protocolVersion,
    String leaseId,
    String operationId,
    String? legacyRaw,
    int localOffsetMinutes,
  );
}
