import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:mychu/apps/charging_pile/charging_pile_api_client.dart';
import 'package:mychu/apps/charging_pile/charging_pile_catalog_document.dart';
import 'package:mychu/apps/charging_pile/charging_pile_http_client.dart';
import 'package:mychu/apps/charging_pile/charging_pile_models.dart';
import 'package:mychu/apps/charging_pile/charging_pile_page.dart';
import 'package:mychu/apps/charging_pile/charging_pile_service.dart';
import 'package:mychu/apps/charging_pile/charging_pile_snapshot_client.dart';
import 'package:mychu/widgets/app_selection.dart';

/// 渭水两台、雁塔一台：用来验证「一次手势只查当前分区」。
const _catalogJson = '''
{
  "schema": 1,
  "areas": [
    {"key": "north", "name": "北门", "location": "渭水-北门"},
    {"key": "teach", "name": "教学区", "location": "雁塔-教学区"}
  ],
  "devices": [
    {"id": "W1", "code": "TY-01", "name": "渭水 TY-01", "area": "north", "location": "渭水-北门", "ports": 2},
    {"id": "W2", "code": "TY-02", "name": "渭水 TY-02", "area": "north", "location": "渭水-北门", "ports": 2},
    {"id": "Y1", "code": "A-01", "name": "雁塔 A-01", "area": "teach", "location": "雁塔-教学区", "ports": 2}
  ]
}
''';

/// 只记录被查询过的设备，返回「两个口都空闲」。
class _RecordingApi implements ChargingPileApi {
  final queried = <String>[];

  @override
  Future<List<ChargingPileSlot>> queryDevice(
    ChargingPileDevice device,
    ChargingPileCancellation cancellation, {
    bool fresh = false,
  }) async {
    queried.add(device.id);
    return const <ChargingPileSlot>[
      ChargingPileSlot(slotId: 1, status: 0),
      ChargingPileSlot(slotId: 2, status: 0),
    ];
  }

  @override
  void close() {}
}

class _Harness {
  _Harness({required this.api, required this.repository});

  final _RecordingApi api;
  final ChargingPileRepository repository;
}

_Harness _harness({required DateTime now, required String snapshotBody}) {
  final api = _RecordingApi();
  final snapshot = ChargingPileSnapshotClient(
    httpClient: ChargingPileHttpClient(
      client: MockClient(
        (_) async => http.Response.bytes(utf8.encode(snapshotBody), 200),
      ),
    ),
  );
  final repository = ChargingPileRepository(
    api: api,
    catalog: ChargingPileCatalogDocument.parse(_catalogJson),
    snapshotClient: snapshot,
    consent: () async => true,
    now: () => now,
  );
  return _Harness(api: api, repository: repository);
}

/// `north` 分区包含哪些设备、采样时刻在哪，都可以指定。
String _snapshotBody({
  required DateTime sampledAt,
  required Map<String, String> northDevices,
  String portsY1 = '00',
}) => jsonEncode({
  'ok': true,
  'areas': [
    {
      'key': 'north',
      'name': '北门',
      'count': northDevices.length,
      'snapshot': {
        'at': sampledAt.millisecondsSinceEpoch ~/ 1000,
        'devices': {
          for (final entry in northDevices.entries)
            entry.key: {'p': entry.value, 'n': 2},
        },
      },
    },
    {
      'key': 'teach',
      'name': '教学区',
      'count': 1,
      'snapshot': {
        'at': sampledAt.millisecondsSinceEpoch ~/ 1000,
        'devices': {
          'Y1': {'p': portsY1, 'n': 2},
        },
      },
    },
  ],
});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  // 时间钉死：per-device 的 5 秒冷却在测试里永远算「刚查过」，
  // 这样「快照会不会把已有状态抹掉」才观察得到。
  final now = DateTime.fromMillisecondsSinceEpoch(1760000000000);

  test('全校快照铺满后一次 /api/pile 都不发', () async {
    final harness = _harness(
      now: now,
      snapshotBody: _snapshotBody(
        sampledAt: now,
        northDevices: {'W1': '00', 'W2': '11'},
      ),
    );
    addTearDown(harness.repository.dispose);

    await harness.repository.refreshSnapshot();

    expect(harness.api.queried, isEmpty);
    expect(harness.repository.stateFor('W1').status?.freeSlots, 2);
    expect(harness.repository.stateFor('W2').status?.freeSlots, 0);
  });

  test('下拉刷新只查当前分区，别的分区不动', () async {
    final harness = _harness(
      now: now,
      snapshotBody: _snapshotBody(
        sampledAt: now,
        northDevices: {'W1': '00', 'W2': '00'},
      ),
    );
    addTearDown(harness.repository.dispose);

    await harness.repository.refreshArea('渭水-北门');

    expect(harness.api.queried, unorderedEquals(<String>['W1', 'W2']));
    expect(harness.api.queried, isNot(contains('Y1')));
  });

  test('比快照更新的实时结果不会被旧快照盖回', () async {
    final harness = _harness(
      now: now,
      snapshotBody: _snapshotBody(
        // 一小时前的采样，且两个口都算占用。
        sampledAt: now.subtract(const Duration(hours: 1)),
        northDevices: {'W1': '11', 'W2': '11'},
      ),
    );
    addTearDown(harness.repository.dispose);

    await harness.repository.refreshArea('渭水-北门');
    expect(harness.repository.stateFor('W1').status?.freeSlots, 2);

    await harness.repository.refreshSnapshot();
    expect(harness.repository.stateFor('W1').status?.freeSlots, 2);
  });

  test('快照里缺某台设备时不清空它已有的状态', () async {
    final harness = _harness(
      now: now,
      // 北门这次只采到 W1：W2 不能被写成「未知」。
      snapshotBody: _snapshotBody(
        sampledAt: now,
        northDevices: {'W1': '00'},
      ),
    );
    addTearDown(harness.repository.dispose);

    await harness.repository.refreshArea('渭水-北门');
    expect(harness.repository.stateFor('W2').status?.freeSlots, 2);

    await harness.repository.refreshSnapshot();
    expect(harness.repository.stateFor('W2').status, isNotNull);
    expect(harness.repository.stateFor('W2').status?.freeSlots, 2);
  });

  testWidgets('旧版本记下的「没有分区」补成该校区第一个分区，不再停在空视图', (tester) async {
    // 面板已经不再提供「全部分区」，旧格式 `校区|` 读回来必须落到具体位置上。
    SharedPreferences.setMockInitialValues({
      'charging_pile.selection.v1': 'weishui|',
    });
    final harness = _harness(
      now: now,
      snapshotBody: _snapshotBody(
        sampledAt: now,
        northDevices: {'W1': '00', 'W2': '00'},
      ),
    );
    addTearDown(harness.repository.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: ChargingPilePage(repositoryForTesting: harness.repository),
      ),
    );
    await tester.pumpAndSettle();

    // 有记忆就不再弹面板，页头直接是渭水的第一个分区。
    expect(find.text('选择校区与分区'), findsNothing);
    expect(find.text('北门'), findsWidgets);
    expect(find.text('TY-01'), findsOneWidget);
    // 首屏仍然只有快照那一个请求，没有任何逐台查询。
    expect(harness.api.queried, isEmpty);
  });

  testWidgets('第一次进页面先让学生选校区和位置，面板里没有「全部分区」', (tester) async {
    final harness = _harness(
      now: now,
      snapshotBody: _snapshotBody(
        sampledAt: now,
        northDevices: {'W1': '00', 'W2': '00'},
      ),
    );
    addTearDown(harness.repository.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: ChargingPilePage(repositoryForTesting: harness.repository),
      ),
    );
    await tester.pumpAndSettle();

    // 本机没记过选区 → 直接弹出「选择校区与分区」。
    expect(find.text('选择校区与分区'), findsOneWidget);
    // 只剩具体分区可选：删掉「全部分区」这一项，避免选完等于没选。
    expect(find.text('全部分区'), findsNothing);
    expect(find.widgetWithText(AppSelectionTile, '北门'), findsOneWidget);
    // 弹面板不等于查询：仍然只有首屏那一个快照请求。
    expect(harness.api.queried, isEmpty);
  });

  testWidgets('选完就把这次选择写回本机', (tester) async {
    final harness = _harness(
      now: now,
      snapshotBody: _snapshotBody(
        sampledAt: now,
        northDevices: {'W1': '00', 'W2': '00'},
      ),
    );
    addTearDown(harness.repository.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: ChargingPilePage(repositoryForTesting: harness.repository),
      ),
    );
    await tester.pumpAndSettle();

    // 面板里的「北门」这一行（页面上还有别的文本也叫北门）。
    await tester.tap(find.widgetWithText(AppSelectionTile, '北门'));
    await tester.pumpAndSettle();

    final preferences = await SharedPreferences.getInstance();
    expect(preferences.getString('charging_pile.selection.v1'), 'weishui|渭水-北门');
    expect(find.text('北门'), findsWidgets);
  });

  testWidgets('记过的选区下次打开直接落回去，不再弹面板', (tester) async {
    SharedPreferences.setMockInitialValues({
      'charging_pile.selection.v1': 'weishui|渭水-北门',
    });
    final harness = _harness(
      now: now,
      snapshotBody: _snapshotBody(
        sampledAt: now,
        northDevices: {'W1': '00', 'W2': '00'},
      ),
    );
    addTearDown(harness.repository.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: ChargingPilePage(repositoryForTesting: harness.repository),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('选择校区与分区'), findsNothing);
    // 页面只留北门那两台，雁塔那台被校区 + 分区过滤掉了。
    expect(find.text('TY-01'), findsOneWidget);
    expect(find.text('A-01'), findsNothing);
  });

  testWidgets('记忆的分区已经被删掉时退到该校区第一个分区，不停在空视图', (tester) async {
    SharedPreferences.setMockInitialValues({
      'charging_pile.selection.v1': 'weishui|渭水-已经不存在的分区',
    });
    final harness = _harness(
      now: now,
      snapshotBody: _snapshotBody(
        sampledAt: now,
        northDevices: {'W1': '00', 'W2': '00'},
      ),
    );
    addTearDown(harness.repository.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: ChargingPilePage(repositoryForTesting: harness.repository),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('全部分区'), findsNothing);
    expect(find.text('北门'), findsWidgets);
    expect(find.text('TY-01'), findsOneWidget);
  });
}
