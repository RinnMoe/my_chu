import 'package:flutter/material.dart';

import '../../capabilities/chaoxing_web_view.dart';
import '../../services/chaoxing/chaoxing_endpoints.dart';
import '../../services/chaoxing/library_seat_focus_source.dart';
import '../app.dart';

const librarySeatAppId = 'feature.library.seat';

final libraryShortReservationApp = AppDefinition(
  requiresCampusAccount: false,
  metadata: AppMetadata(
    id: 'feature.library.seat.short',
    name: '图书馆短约',
    description: '使用学习通账号打开图书馆短约座位预约。',
    iconCodePoint: Icons.event_available_outlined.codePoint,
    category: AppCategory.learning,
    developmentFlag: DevelopmentFlag.none,
  ),
  builder:
      (_) => ChaoxingWebViewCapability.pageFor(
        title: '图书馆短约',
        url: ChaoxingEndpoints.libraryShortReservation,
        onClosed: LibrarySeatFocusSource.instance.invalidate,
      ),
);

final libraryLongReservationApp = AppDefinition(
  requiresCampusAccount: false,
  metadata: AppMetadata(
    id: 'feature.library.seat.long',
    name: '图书馆长约',
    description: '使用学习通账号打开图书馆长约座位预约。',
    iconCodePoint: Icons.date_range_outlined.codePoint,
    category: AppCategory.learning,
    developmentFlag: DevelopmentFlag.none,
  ),
  builder:
      (_) => ChaoxingWebViewCapability.pageFor(
        title: '图书馆长约',
        url: ChaoxingEndpoints.libraryLongReservation,
        onClosed: LibrarySeatFocusSource.instance.invalidate,
      ),
);

final librarySeatApp = AppDefinition.group(
  metadata: AppMetadata(
    id: librarySeatAppId,
    name: '图书馆预约',
    description: '使用学习通账号打开图书馆短约或长约座位预约。',
    iconCodePoint: Icons.event_seat_outlined.codePoint,
    category: AppCategory.learning,
    developmentFlag: DevelopmentFlag.none,
  ),
  entries: [
    AppGroupEntry(app: libraryShortReservationApp, label: '短约'),
    AppGroupEntry(app: libraryLongReservationApp, label: '长约'),
  ],
);
