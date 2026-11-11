import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:latlong2/latlong.dart';
import 'package:miriago/app_theme.dart';
import 'package:miriago/data/sample_pilgrimage_repository.dart';
import 'package:miriago/map/offline_map_regions.dart';
import 'package:miriago/map/route_leg_cache.dart';
import 'package:miriago/map/valhalla_route_client.dart';
import 'package:miriago/plan/offline_prep.dart';
import 'package:miriago/plan/offline_prep_sheet.dart';
import 'package:miriago/plan/pilgrimage_models.dart';
import 'package:miriago/settings/offline_data_cleanup_card.dart';

class _MemoryLegStore implements RouteLegStore {
  _MemoryLegStore({this.supported = true});

  final bool supported;
  String? contents;

  @override
  bool get isSupported => supported;

  @override
  Future<String?> read() async => contents;

  @override
  Future<void> write(String value) async => contents = value;

  @override
  Future<void> delete() async => contents = null;

  @override
  Future<int> byteCount() async => contents?.length ?? 0;
}

class _FakeMapStore implements OfflineMapStore {
  _FakeMapStore({this.supported = true});

  final bool supported;

  /// Listed from creation, like MapLibre's database.
  final maps = <OfflineGroupMap>[];
  final completed = <int>{};
  final deleted = <int>[];
  var downloads = 0;

  /// When set, downloads wait for it before finishing.
  Completer<void>? hold;

  /// When set, listing waits for it.
  Completer<void>? listHold;

  /// Downloads report no progress at all (as Android may, until tiles
  /// arrive).
  var silent = false;

  /// Downloads (by number, from 1) that fail.
  final failingDownloads = <int>{};

  /// Regions whose deletion throws.
  final undeletable = <int>{};

  @override
  bool get isSupported => supported;

  @override
  Future<List<OfflineGroupMap>> groupMaps() async {
    final gate = listHold;
    if (gate != null) await gate.future;
    return [
      for (final map in maps)
        OfflineGroupMap(
          regionId: map.regionId,
          planId: map.planId,
          groupId: map.groupId,
          signature: map.signature,
          styleUrl: map.styleUrl,
          tileTemplate: map.tileTemplate,
          complete: completed.contains(map.regionId),
          attempt: map.attempt,
        ),
    ];
  }

  void addCompleted(OfflineGroupMap map) {
    maps.add(map);
    completed.add(map.regionId);
  }

  @override
  Stream<OfflineMapProgress> download({
    required String styleUrl,
    required OfflineMapBounds bounds,
    required double pixelDensity,
    required Map<String, Object?> metadata,
  }) async* {
    downloads++;
    final number = downloads;
    final id = 100 + number;
    maps.add(
      OfflineGroupMap.fromRegion(
        id: id,
        styleUrl: styleUrl,
        metadata: metadata,
      )!,
    );
    if (!silent) {
      yield OfflineMapProgress(
        loadedTiles: 0,
        totalTiles: 10,
        loadedBytes: 0,
        done: false,
        regionId: id,
      );
    }
    final gate = hold;
    if (gate != null) await gate.future;
    if (failingDownloads.contains(number)) {
      throw StateError('network');
    }
    yield OfflineMapProgress(
      loadedTiles: 10,
      totalTiles: 10,
      loadedBytes: 1000,
      done: true,
      regionId: id,
    );
  }

  @override
  Future<void> markComplete(int regionId, {String? tileTemplate}) async {
    completed.add(regionId);
    templates[regionId] = tileTemplate;
  }

  final templates = <int, String?>{};

  @override
  Future<void> delete(int regionId) async {
    if (undeletable.contains(regionId)) throw StateError('busy');
    deleted.add(regionId);
    completed.remove(regionId);
    maps.removeWhere((map) => map.regionId == regionId);
  }
}

const _work = PilgrimageWork(
  id: 'work',
  title: '作品',
  subtitle: '',
  city: '宇治',
  source: WorkSource.manual,
);

PilgrimagePoint _point(String id, String group, int order, double lat) =>
    PilgrimagePoint(
      id: id,
      work: _work,
      name: id,
      subtitle: '',
      position: LatLng(lat, 135.8),
      episodeLabel: 'EP 1',
      referenceLabel: '手动',
      groupId: group,
      groupOrderIndex: order,
    );

PilgrimagePlanGroup _groupOf(String id, int order) => PilgrimagePlanGroup(
  id: id,
  name: '片区$id',
  orderIndex: order,
  orderMode: PlanGroupOrderMode.manual,
  createdAt: DateTime(2026),
);

final _plan = PilgrimagePlan(
  id: 'plan',
  name: '宇治',
  area: '宇治',
  works: const [_work],
  groups: [_groupOf('a', 0), _groupOf('b', 1)],
  points: [
    _point('a1', 'a', 0, 34.890),
    _point('a2', 'a', 1, 34.892),
    _point('a3', 'a', 2, 34.894),
    // Far from a3: its own walk.
    _point('b1', 'b', 0, 34.950),
    _point('b2', 'b', 1, 34.951),
  ],
  createdAt: DateTime(2026),
  updatedAt: DateTime(2026),
);

ValhallaRouteClient _routeClient({void Function()? onRequest}) =>
    ValhallaRouteClient(
      client: MockClient((request) async {
        onRequest?.call();
        final body = jsonDecode(request.body) as Map<String, Object?>;
        final stops = [
          for (final location in body['locations'] as List)
            LatLng(
              ((location as Map)['lat'] as num).toDouble(),
              (location['lon'] as num).toDouble(),
            ),
        ];
        return http.Response(
          jsonEncode({
            'trip': {
              'summary': {'length': 0.2, 'time': 150},
              'legs': [
                for (var i = 1; i < stops.length; i += 1)
                  {
                    'shape': encodePolyline6([stops[i - 1], stops[i]]),
                    'summary': {'length': 0.2, 'time': 150},
                    'maneuvers': [
                      {
                        'type': 4,
                        'instruction': 'Arrive.',
                        'length': 0,
                        'begin_shape_index': 1,
                        'end_shape_index': 1,
                      },
                    ],
                  },
              ],
            },
          }),
          200,
        );
      }),
    );

OfflinePrepServices _services({
  required RouteLegCache legCache,
  required OfflineMapStore mapStore,
  ValhallaRouteClient? routeClient,
  AppSettings settings = const AppSettings(),
  String? tileTemplate = 'v1/{z}/{x}/{y}.pbf',
  Duration mapStallTimeout = const Duration(seconds: 90),
}) => OfflinePrepServices(
  repository: SamplePilgrimageRepository(plans: [_plan]),
  settings: settings,
  routeClient: routeClient ?? _routeClient(),
  legCache: legCache,
  mapStore: mapStore,
  pixelDensity: 2,
  tileTemplate: () async => tileTemplate,
  mapStallTimeout: mapStallTimeout,
);

void main() {
  test('a group box covers its points plus a margin, in few tiles', () {
    final bounds = offlineMapBoundsFor([
      const LatLng(34.890, 135.800),
      const LatLng(34.894, 135.805),
    ])!;
    expect(bounds.south, lessThan(34.890 - 0.004));
    expect(bounds.north, greaterThan(34.894 + 0.004));
    expect(bounds.west, lessThan(135.800 - 0.005));
    final tiles = offlineMapTileCount(bounds);
    expect(tiles, inInclusiveRange(5, 30));
    expect(offlineMapBoundsFor(const []), isNull);
  });

  test('only OpenFreeMap styles are downloaded', () {
    expect(offlineMapStyleUrl(const AppSettings()), isNotNull);
    expect(
      offlineMapStyleUrl(
        const AppSettings(mapTileProvider: MapTileProvider.openStreetMap),
      ),
      isNull,
    );
  });

  test('group maps from other apps or plans are told apart', () {
    final metadata = OfflineGroupMap.metadata(
      planId: 'plan',
      groupId: 'a',
      signature: 's',
      downloadedAt: DateTime.utc(2026),
    );
    final map = OfflineGroupMap.fromRegion(
      id: 1,
      styleUrl: 'style',
      metadata: metadata,
    )!;
    expect(map.groupId, 'a');
    expect(map.downloadedAt, DateTime.utc(2026));
    expect(
      OfflineGroupMap.fromRegion(id: 2, styleUrl: 'style', metadata: const {}),
      isNull,
    );
  });

  test('preparing a group caches its legs and map', () async {
    final legCache = RouteLegCache(storeOverride: _MemoryLegStore());
    await legCache.ensureLoaded();
    final mapStore = _FakeMapStore();
    final services = _services(legCache: legCache, mapStore: mapStore);
    final task = OfflinePrepTask(planId: 'plan');

    var statuses = offlineStatusesFor(
      plan: _plan,
      legCache: legCache,
      maps: await mapStore.groupMaps(),
      mapStyleUrl: offlineMapStyleUrl(services.settings),
      mapsSupported: true,
    );
    expect(statuses.map((s) => s.group.id), ['a', 'b']);
    expect(statuses.first.legsTotal, 2);
    expect(statuses.first.mapState, OfflineMapState.missing);
    expect(statuses.first.ready, isFalse);

    await task.prepare(['a'], services);
    expect(task.errors, isEmpty);
    expect(mapStore.downloads, 1);

    statuses = offlineStatusesFor(
      plan: _plan,
      legCache: legCache,
      maps: await mapStore.groupMaps(),
      mapStyleUrl: offlineMapStyleUrl(services.settings),
      mapsSupported: true,
    );
    expect(statuses.first.legsMissing, 0);
    expect(statuses.first.mapState, OfflineMapState.ready);
    expect(statuses.first.ready, isTrue);
    expect(statuses.last.ready, isFalse);

    // Already there: nothing downloaded again.
    await task.prepare(['a'], services);
    expect(mapStore.downloads, 1);
  });

  test('a moved group downloads again and replaces its old map', () async {
    final legCache = RouteLegCache(storeOverride: _MemoryLegStore());
    final mapStore = _FakeMapStore()
      ..addCompleted(
        OfflineGroupMap.fromRegion(
          id: 7,
          styleUrl: offlineMapStyleUrl(const AppSettings())!,
          metadata: OfflineGroupMap.metadata(
            planId: 'plan',
            groupId: 'b',
            signature: 'old',
            downloadedAt: DateTime(2025),
          ),
        )!,
      );
    final statuses = offlineStatusesFor(
      plan: _plan,
      legCache: legCache,
      maps: await mapStore.groupMaps(),
      mapStyleUrl: offlineMapStyleUrl(const AppSettings()),
      mapsSupported: true,
    );
    expect(statuses.last.mapState, OfflineMapState.outdated);

    final task = OfflinePrepTask(planId: 'plan');
    await task.prepare([
      'b',
    ], _services(legCache: legCache, mapStore: mapStore));
    expect(mapStore.deleted, [7]);
    expect(mapStore.maps.single.groupId, 'b');
    expect(mapStore.maps.single.signature, isNot('old'));
  });

  test('stopping removes a half-downloaded map', () async {
    final legCache = RouteLegCache(storeOverride: _MemoryLegStore());
    final mapStore = _FakeMapStore()..hold = Completer<void>();
    final task = OfflinePrepTask(planId: 'plan');
    final done = task.prepare([
      'a',
      'b',
    ], _services(legCache: legCache, mapStore: mapStore));
    while (task.step != OfflinePrepStep.map) {
      await pumpEventQueue();
    }
    task.cancel();
    await done;
    expect(task.isRunning, isFalse);
    expect(mapStore.deleted, [101]);
    // The second group was never started.
    expect(mapStore.downloads, 1);
    expect(task.errors, isEmpty);
  });

  test('an unfinished download is not ready and is replaced', () async {
    final legCache = RouteLegCache(storeOverride: _MemoryLegStore());
    final mapStore = _FakeMapStore()..hold = Completer<void>();
    final services = _services(legCache: legCache, mapStore: mapStore);
    final task = OfflinePrepTask(planId: 'plan');
    // The app is "closed" mid-download: the region stays, unfinished.
    unawaited(task.prepare(['a'], services));
    while (mapStore.downloads == 0) {
      await pumpEventQueue();
    }
    var status = offlineStatusesFor(
      plan: _plan,
      legCache: legCache,
      maps: await mapStore.groupMaps(),
      mapStyleUrl: offlineMapStyleUrl(services.settings),
      mapsSupported: true,
    ).first;
    expect(status.mapState, OfflineMapState.outdated);
    expect(status.ready, isFalse);
    task.cancel();
    await task.finished;

    // A leftover from an earlier run is removed before downloading again.
    mapStore
      ..hold = null
      ..maps.add(
        OfflineGroupMap.fromRegion(
          id: 50,
          styleUrl: offlineMapStyleUrl(services.settings)!,
          metadata: OfflineGroupMap.metadata(
            planId: 'plan',
            groupId: 'a',
            signature: offlineMapBoundsFor([
              for (final point in _plan.points.take(3)) point.position,
            ])!.signature,
            downloadedAt: DateTime(2026),
          ),
        )!,
      );
    await task.prepare(['a'], services);
    expect(mapStore.deleted, contains(50));
    status = offlineStatusesFor(
      plan: _plan,
      legCache: legCache,
      maps: await mapStore.groupMaps(),
      mapStyleUrl: offlineMapStyleUrl(services.settings),
      mapsSupported: true,
    ).first;
    expect(status.mapState, OfflineMapState.ready);
  });

  test('a map of older OpenFreeMap data needs downloading again', () async {
    final legCache = RouteLegCache(storeOverride: _MemoryLegStore());
    final mapStore = _FakeMapStore();
    final task = OfflinePrepTask(planId: 'plan');
    await task.prepare([
      'a',
    ], _services(legCache: legCache, mapStore: mapStore));
    final maps = await mapStore.groupMaps();
    final styleUrl = offlineMapStyleUrl(const AppSettings());
    GroupOfflineStatus statusWith(String? template) => offlineStatusesFor(
      plan: _plan,
      legCache: legCache,
      maps: maps,
      mapStyleUrl: styleUrl,
      mapsSupported: true,
      currentTileTemplate: template,
    ).first;
    expect(statusWith('v1/{z}/{x}/{y}.pbf').mapState, OfflineMapState.ready);
    // Offline: the version cannot be checked, the map is kept.
    expect(statusWith(null).mapState, OfflineMapState.ready);
    expect(statusWith('v2/{z}/{x}/{y}.pbf').mapState, OfflineMapState.outdated);

    await task.prepare(
      ['a'],
      _services(
        legCache: legCache,
        mapStore: mapStore,
        tileTemplate: 'v2/{z}/{x}/{y}.pbf',
      ),
    );
    expect(mapStore.downloads, 2);
    expect(mapStore.deleted, [101]);
  });

  test('stopping before the download starts downloads nothing', () async {
    final legCache = RouteLegCache(storeOverride: _MemoryLegStore());
    final mapStore = _FakeMapStore()..listHold = Completer<void>();
    final task = OfflinePrepTask(planId: 'plan');
    final done = task.prepare([
      'a',
    ], _services(legCache: legCache, mapStore: mapStore));
    while (task.step != OfflinePrepStep.routes) {
      await pumpEventQueue();
    }
    await pumpEventQueue();
    task.cancel();
    mapStore.listHold!.complete();
    await done;
    expect(mapStore.downloads, 0);
    // Rows cannot queue more while stopping.
    expect(task.isRunning, isFalse);
  });

  test('a failed download is retried once, then reported', () async {
    final legCache = RouteLegCache(storeOverride: _MemoryLegStore());
    final mapStore = _FakeMapStore()..failingDownloads.add(1);
    final task = OfflinePrepTask(planId: 'plan');
    final services = _services(legCache: legCache, mapStore: mapStore);
    await task.prepare(['a'], services);
    expect(mapStore.downloads, 2);
    expect(mapStore.deleted, [101]);
    expect(task.errors, isEmpty);

    mapStore.failingDownloads.addAll({3, 4});
    await task.prepare(['b'], services);
    expect(task.errors['b'], contains('地图下载失败'));
  });

  test('a stalled download is given up', () async {
    final legCache = RouteLegCache(storeOverride: _MemoryLegStore());
    final mapStore = _FakeMapStore()..hold = Completer<void>();
    final task = OfflinePrepTask(planId: 'plan');
    await task.prepare(
      ['a'],
      _services(
        legCache: legCache,
        mapStore: mapStore,
        mapStallTimeout: const Duration(milliseconds: 50),
      ),
    );
    expect(task.errors['a'], contains('没有进展'));
    expect(mapStore.deleted, [101, 102]);
    expect(task.isRunning, isFalse);
  });

  test(
    'a stalled download that never named its region is still removed',
    () async {
      final legCache = RouteLegCache(storeOverride: _MemoryLegStore());
      final mapStore = _FakeMapStore()
        ..hold = Completer<void>()
        ..silent = true;
      final task = OfflinePrepTask(planId: 'plan');
      await task.prepare(
        ['a'],
        _services(
          legCache: legCache,
          mapStore: mapStore,
          mapStallTimeout: const Duration(milliseconds: 50),
        ),
      );
      expect(task.errors['a'], contains('没有进展'));
      expect(mapStore.deleted, [101, 102]);
      expect(mapStore.maps, isEmpty);
    },
  );

  test('a finished map records its tile version', () async {
    final mapStore = _FakeMapStore();
    await OfflinePrepTask(planId: 'plan').prepare(
      ['a'],
      _services(
        legCache: RouteLegCache(storeOverride: _MemoryLegStore()),
        mapStore: mapStore,
      ),
    );
    expect(mapStore.templates, {101: 'v1/{z}/{x}/{y}.pbf'});
  });

  test('an old map that cannot be deleted does not cost the new one', () async {
    final legCache = RouteLegCache(storeOverride: _MemoryLegStore());
    final mapStore = _FakeMapStore()
      ..addCompleted(
        OfflineGroupMap.fromRegion(
          id: 7,
          styleUrl: offlineMapStyleUrl(const AppSettings())!,
          metadata: OfflineGroupMap.metadata(
            planId: 'plan',
            groupId: 'a',
            signature: 'old',
            downloadedAt: DateTime(2025),
          ),
        )!,
      )
      ..undeletable.add(7);
    final task = OfflinePrepTask(planId: 'plan');
    await task.prepare([
      'a',
    ], _services(legCache: legCache, mapStore: mapStore));
    expect(task.errors, isEmpty);
    expect(mapStore.completed, contains(101));
    expect(mapStore.deleted, isEmpty);
  });

  test('screens pick up a newer plan once per change', () async {
    final task = OfflinePrepTask(planId: 'plan');
    final legCache = RouteLegCache(
      storeOverride: _MemoryLegStore(supported: false),
    );
    final revision = task.planRevision;
    await task.prepare(
      ['a'],
      _services(legCache: legCache, mapStore: _FakeMapStore(supported: false)),
    );
    // No images to cache in this plan: nothing new for screens.
    expect(task.planRevision, revision);
    expect(task.updatedPlan, isNull);
  });

  test('without route or map storage only images are prepared', () async {
    var requests = 0;
    final legCache = RouteLegCache(
      storeOverride: _MemoryLegStore(supported: false),
    );
    final mapStore = _FakeMapStore(supported: false);
    final task = OfflinePrepTask(planId: 'plan');
    await task.prepare(
      ['a'],
      _services(
        legCache: legCache,
        mapStore: mapStore,
        routeClient: _routeClient(onRequest: () => requests++),
      ),
    );
    expect(requests, 0);
    expect(mapStore.downloads, 0);
    final status = offlineStatusesFor(
      plan: _plan,
      legCache: legCache,
      maps: const [],
      mapStyleUrl: offlineMapStyleUrl(const AppSettings()),
      mapsSupported: false,
    ).first;
    expect(status.mapState, OfflineMapState.unsupported);
    expect(status.ready, isTrue);
  });

  test('route failures are reported per group', () async {
    final legCache = RouteLegCache(storeOverride: _MemoryLegStore());
    final failing = ValhallaRouteClient(
      client: MockClient((_) async => http.Response('down', 503)),
    );
    final task = OfflinePrepTask(planId: 'plan');
    await task.prepare(
      ['a'],
      _services(
        legCache: legCache,
        mapStore: _FakeMapStore(),
        routeClient: failing,
      ),
    );
    expect(task.errors['a'], contains('步行路线'));
  });

  testWidgets('the sheet prepares one group and marks it ready', (
    tester,
  ) async {
    final legCache = RouteLegCache(storeOverride: _MemoryLegStore());
    await tester.runAsync(legCache.ensureLoaded);
    final mapStore = _FakeMapStore();
    final task = OfflinePrepTask(planId: 'plan');
    final services = _services(legCache: legCache, mapStore: mapStore);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: Scaffold(
          body: OfflinePrepSheet(
            task: task,
            services: services,
            currentPlan: () => _plan,
            planChanges: ChangeNotifier(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('片区a'), findsOneWidget);
    expect(find.text('路线 0/2'), findsOneWidget);
    expect(find.textContaining('地图 约'), findsNWidgets(2));
    expect(find.text('准备全部未就绪片区（2）'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('offline-prep-group-a')));
    await tester.pumpAndSettle();
    expect(task.isRunning, isFalse);
    expect(find.byKey(const ValueKey('offline-prep-ready-a')), findsOneWidget);
    expect(find.text('路线 2/2'), findsOneWidget);
    expect(find.text('地图已下载'), findsOneWidget);
    expect(find.text('准备全部未就绪片区（1）'), findsOneWidget);
  });

  testWidgets('cached routes and maps can be removed', (tester) async {
    final legCache = RouteLegCache(storeOverride: _MemoryLegStore());
    await legCache.ensureLoaded();
    await legCache.putAll([
      CachedRouteLeg(
        from: const LatLng(34.89, 135.8),
        to: const LatLng(34.891, 135.8),
        shape: const [LatLng(34.89, 135.8), LatLng(34.891, 135.8)],
        maneuvers: const [],
        distanceKm: 0.1,
        duration: const Duration(minutes: 1),
        cachedAt: DateTime(2026),
      ),
    ]);
    final mapStore = _FakeMapStore()
      ..maps.add(
        OfflineGroupMap.fromRegion(
          id: 9,
          styleUrl: 'style',
          metadata: OfflineGroupMap.metadata(
            planId: 'plan',
            groupId: 'a',
            signature: 's',
            downloadedAt: DateTime(2026),
          ),
        )!,
      );
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: Scaffold(
          body: OfflineDataCleanupCard(legCache: legCache, mapStore: mapStore),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('1 段'), findsOneWidget);
    expect(find.text('1 个片区'), findsOneWidget);

    await tester.tap(find.text('清除'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '清除'));
    await tester.pumpAndSettle();
    expect(legCache.length, 0);
    expect(find.textContaining('0 段'), findsOneWidget);

    await tester.tap(find.text('全部删除'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '删除'));
    await tester.pumpAndSettle();
    expect(mapStore.deleted, [9]);
    expect(find.text('0 个片区'), findsOneWidget);
  });
}
