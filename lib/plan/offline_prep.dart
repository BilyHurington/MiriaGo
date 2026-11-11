import 'dart:async';

import 'package:flutter/foundation.dart';

import '../data/pilgrimage_repository.dart';
import '../map/offline_map_regions.dart';
import '../map/route_leg_cache.dart';
import '../map/valhalla_route_client.dart';
import 'pilgrimage_models.dart';
import 'plan_group_utils.dart';
import 'reference_full_cache_runner.dart';
import 'reference_image_status.dart';

enum OfflineMapState {
  /// This device or map source cannot store maps.
  unsupported,
  missing,

  /// Downloaded for points that have since moved, another style, or an
  /// older version of the map data; or the download never finished.
  outdated,

  /// The group spreads over too large an area to download.
  tooLarge,
  ready,
}

/// What a group has ready for use without a connection.
@immutable
class GroupOfflineStatus {
  const GroupOfflineStatus({
    required this.group,
    required this.referencesTotal,
    required this.referencesMissing,
    required this.routesSupported,
    required this.legsTotal,
    required this.legsMissing,
    required this.mapState,
    this.bounds,
    this.tiles = 0,
  });

  final PlanGroupBucket group;
  final int referencesTotal;
  final int referencesMissing;
  final bool routesSupported;
  final int legsTotal;
  final int legsMissing;
  final OfflineMapState mapState;
  final OfflineMapBounds? bounds;
  final int tiles;

  int get estimatedMapBytes => tiles * offlineMapEstimatedBytesPerTile;

  /// Everything this device can keep is kept. A group too large for a map
  /// download counts as ready once its images and routes are, so it does
  /// not stay pending forever.
  bool get ready =>
      referencesMissing == 0 &&
      (!routesSupported || legsMissing == 0) &&
      mapState != OfflineMapState.missing &&
      mapState != OfflineMapState.outdated;

  /// The group's map works offline too.
  bool get hasOfflineMap => mapState == OfflineMapState.ready;
}

/// The status of each ordered group of [plan] (ungrouped points have no
/// itinerary and are left out).
List<GroupOfflineStatus> offlineStatusesFor({
  required PilgrimagePlan plan,
  required RouteLegCache legCache,
  required List<OfflineGroupMap> maps,
  required String? mapStyleUrl,
  required bool mapsSupported,
  String? currentTileTemplate,
}) {
  final groups = planGroupBuckets(plan, const {});
  return [
    for (var index = 0; index < groups.length; index += 1)
      if (!groups[index].isUngrouped && groups[index].points.isNotEmpty)
        _statusFor(
          plan: plan,
          groups: groups,
          index: index,
          legCache: legCache,
          maps: maps,
          mapStyleUrl: mapsSupported ? mapStyleUrl : null,
          currentTileTemplate: currentTileTemplate,
        ),
  ];
}

GroupOfflineStatus _statusFor({
  required PilgrimagePlan plan,
  required List<PlanGroupBucket> groups,
  required int index,
  required RouteLegCache legCache,
  required List<OfflineGroupMap> maps,
  required String? mapStyleUrl,
  required String? currentTileTemplate,
}) {
  final group = groups[index];
  final pairs = routeLegPairs(routeStopsForGroup(groups, index)).toList();
  final bounds = offlineMapBoundsFor([
    for (final point in group.points)
      if (point.hasCoordinate) point.position,
  ]);
  final tiles = bounds == null ? 0 : offlineMapTileCount(bounds);
  final OfflineMapState mapState;
  if (mapStyleUrl == null || bounds == null) {
    mapState = OfflineMapState.unsupported;
  } else if (tiles > offlineMapMaxTiles) {
    mapState = OfflineMapState.tooLarge;
  } else {
    final stored = maps.where(
      (map) => map.planId == plan.id && map.groupId == group.id,
    );
    mapState =
        stored.any(
          (map) => offlineGroupMapIsCurrent(
            map,
            bounds: bounds,
            styleUrl: mapStyleUrl,
            tileTemplate: currentTileTemplate,
          ),
        )
        ? OfflineMapState.ready
        : stored.isEmpty
        ? OfflineMapState.missing
        : OfflineMapState.outdated;
  }
  return GroupOfflineStatus(
    group: group,
    referencesTotal: group.points.where(hasRemoteReferenceImage).length,
    referencesMissing: pointsNeedingFullReferenceCache(group.points).length,
    routesSupported: legCache.isSupported,
    legsTotal: pairs.length,
    legsMissing: legCache.isSupported
        ? pairs.where((pair) => legCache.leg(pair.$1, pair.$2) == null).length
        : 0,
    mapState: mapState,
    bounds: bounds,
    tiles: tiles,
  );
}

/// [map] is a finished download of [bounds] in [styleUrl], of the current
/// map data when [tileTemplate] (the current one) is known.
bool offlineGroupMapIsCurrent(
  OfflineGroupMap map, {
  required OfflineMapBounds bounds,
  required String styleUrl,
  required String? tileTemplate,
}) =>
    map.complete &&
    map.signature == bounds.signature &&
    map.styleUrl == styleUrl &&
    (tileTemplate == null ||
        map.tileTemplate == null ||
        map.tileTemplate == tileTemplate);

enum OfflinePrepStep { references, routes, map }

/// What preparing needs; replaced in tests.
class OfflinePrepServices {
  const OfflinePrepServices({
    required this.repository,
    required this.settings,
    required this.routeClient,
    required this.legCache,
    required this.mapStore,
    required this.pixelDensity,
    this.tileTemplate = fetchOpenFreeMapTileTemplate,
    this.mapStallTimeout = const Duration(seconds: 90),
    this.warmMapStyle,
  });

  final PilgrimageRepository repository;
  final AppSettings settings;
  final ValhallaRouteClient routeClient;
  final RouteLegCache legCache;
  final OfflineMapStore mapStore;
  final double pixelDensity;

  /// The current OpenFreeMap tile template (see
  /// [fetchOpenFreeMapTileTemplate]).
  final Future<String?> Function() tileTemplate;

  /// A map download without progress for this long is given up.
  final Duration mapStallTimeout;

  /// Saves the localized map style for use without a connection.
  final Future<void> Function(String styleUrl)? warmMapStyle;
}

/// Prepares groups of one plan for offline use, one group and one step at
/// a time. Outlives the sheet that started it.
class OfflinePrepTask extends ChangeNotifier {
  static final _tasks = Expando<Map<String, OfflinePrepTask>>();

  /// How many plans are being prepared; the cleanup page listens to it.
  static final running = ValueNotifier<int>(0);

  static OfflinePrepTask forPlan(Object repository, String planId) {
    final tasks = _tasks[repository] ??= {};
    return tasks.putIfAbsent(planId, () => OfflinePrepTask(planId: planId));
  }

  /// Some plan is being prepared (deleting maps now would disturb it).
  static bool get anyRunning => running.value > 0;

  OfflinePrepTask({required this.planId});

  final String planId;

  bool isRunning = false;
  String? groupId;
  OfflinePrepStep? step;

  /// Progress of [step], when known.
  double? fraction;

  /// Groups waiting after [groupId].
  List<String> queued = const [];

  /// Problems of the last run, per group.
  final errors = <String, String>{};

  /// The plan with newly cached images, for open screens to pick up once:
  /// [planRevision] grows each time it changes.
  PilgrimagePlan? updatedPlan;
  var planRevision = 0;

  /// Group maps after the last change, for the sheet to refresh from.
  var mapsGeneration = 0;

  var _cancelled = false;
  final _cancelSignals = <Completer<void>>{};
  Future<void> _finished = Future.value();
  DateTime _lastProgressNotice = DateTime.fromMillisecondsSinceEpoch(0);

  bool get isCancelled => _cancelled;
  Future<void> get finished => _finished;

  void cancel() {
    if (!isRunning || _cancelled) return;
    _cancelled = true;
    for (final signal in _cancelSignals) {
      if (!signal.isCompleted) signal.complete();
    }
    notifyListeners();
  }

  /// Prepares [groupIds] in order; a running task only adds them to the
  /// queue. Ignored while stopping.
  Future<void> prepare(List<String> groupIds, OfflinePrepServices services) {
    if (isRunning) {
      if (_cancelled) return _finished;
      queued = [
        ...queued,
        for (final id in groupIds)
          if (id != groupId && !queued.contains(id)) id,
      ];
      notifyListeners();
      return _finished;
    }
    final done = Completer<void>();
    _finished = done.future;
    isRunning = true;
    running.value += 1;
    _cancelled = false;
    updatedPlan = null;
    queued = List.of(groupIds);
    for (final id in groupIds) {
      errors.remove(id);
    }
    notifyListeners();
    unawaited(_run(services).whenComplete(done.complete));
    return _finished;
  }

  Future<void> _run(OfflinePrepServices services) async {
    try {
      while (queued.isNotEmpty && !_cancelled) {
        final id = queued.first;
        queued = queued.sublist(1);
        groupId = id;
        step = null;
        fraction = null;
        errors.remove(id);
        notifyListeners();
        try {
          final problems = await _prepareGroup(id, services);
          if (problems.isNotEmpty) errors[id] = problems.join('；');
        } on Object catch (error) {
          debugPrint('Offline preparation of $id failed: $error');
          errors[id] = '准备失败，请重试';
        }
      }
    } finally {
      isRunning = false;
      running.value -= 1;
      groupId = null;
      step = null;
      fraction = null;
      queued = const [];
      notifyListeners();
    }
  }

  /// Progress notices are limited to whole percents and a few per second;
  /// every listener rebuilds on each.
  void _setStep(OfflinePrepStep value, [double? progress]) {
    final now = DateTime.now();
    final changed =
        value != step ||
        (progress == null) != (fraction == null) ||
        (progress != null &&
            fraction != null &&
            (progress - fraction!).abs() >= 0.01 &&
            now.difference(_lastProgressNotice) >=
                const Duration(milliseconds: 200)) ||
        progress == 1;
    step = value;
    if (!changed) return;
    fraction = progress;
    _lastProgressNotice = now;
    notifyListeners();
  }

  void _planUpdated(PilgrimagePlan plan) {
    updatedPlan = plan;
    planRevision += 1;
    notifyListeners();
  }

  Future<PilgrimagePlan?> _loadPlan(PilgrimageRepository repository) async {
    for (final plan in await repository.loadPlans()) {
      if (plan.id == planId) return plan;
    }
    return null;
  }

  Future<List<String>> _prepareGroup(
    String id,
    OfflinePrepServices services,
  ) async {
    final problems = <String>[];
    var plan = await _loadPlan(services.repository);
    if (plan == null) return const ['计划已不存在'];
    var groups = planGroupBuckets(plan, const {});
    var index = groups.indexWhere((group) => group.id == id);
    if (index < 0) return const ['片区已不存在'];
    final pointIds = {for (final point in groups[index].points) point.id};

    // 1. Reference images.
    _setStep(OfflinePrepStep.references, 0);
    ReferenceFullCacheProgress? images;
    plan = await cacheFullReferenceImages(
      plan: plan,
      repository: services.repository,
      pointIds: pointIds,
      isCancelled: () => _cancelled,
      imageSource: services.settings.anitabiImageSource,
      maxConcurrent: services.settings.mapThumbnailConcurrentLoads,
      onPlanUpdated: _planUpdated,
      onProgress: (progress) {
        images = progress;
        _setStep(
          OfflinePrepStep.references,
          progress.total == 0 ? 1 : progress.processed / progress.total,
        );
      },
    );
    if (_cancelled) return problems;
    if ((images?.failed ?? 0) > 0) {
      problems.add('${images!.failed} 张参考图下载失败');
    }

    // 2. Walking legs (phones only).
    if (services.legCache.isSupported) {
      _setStep(OfflinePrepStep.routes);
      groups = planGroupBuckets(plan, const {});
      index = groups.indexWhere((group) => group.id == id);
      if (index >= 0) {
        final result = await cacheGroupRouteLegs(
          groups: groups,
          groupIndex: index,
          client: services.routeClient,
          baseUrl: services.settings.valhallaBaseUrl,
          cache: services.legCache,
          isCancelled: () => _cancelled,
        );
        if (_cancelled) return problems;
        if (!result.complete) {
          final missing = result.requested - result.cached;
          problems.add(missing > 0 ? '$missing 段步行路线未能缓存' : '步行路线缓存失败');
        }
      }
    }

    // 3. The map around the group.
    final styleUrl = offlineMapStyleUrl(services.settings);
    if (services.mapStore.isSupported && styleUrl != null && index >= 0) {
      final bounds = offlineMapBoundsFor([
        for (final point in groups[index].points)
          if (point.hasCoordinate) point.position,
      ]);
      if (bounds != null) {
        final problem = await _downloadMap(
          services: services,
          styleUrl: styleUrl,
          bounds: bounds,
          groupId: id,
        );
        if (problem != null) problems.add(problem);
      }
    }
    return problems;
  }

  /// Null when the map is ready (or the task was cancelled).
  Future<String?> _downloadMap({
    required OfflinePrepServices services,
    required String styleUrl,
    required OfflineMapBounds bounds,
    required String groupId,
  }) async {
    final store = services.mapStore;
    final template = await services.tileTemplate();
    if (_cancelled) return null;
    final existing = (await store.groupMaps())
        .where((map) => map.planId == planId && map.groupId == groupId)
        .toList(growable: false);
    if (_cancelled) return null;
    if (existing.any(
      (map) => offlineGroupMapIsCurrent(
        map,
        bounds: bounds,
        styleUrl: styleUrl,
        tileTemplate: template,
      ),
    )) {
      return null;
    }
    if (offlineMapTileCount(bounds) > offlineMapMaxTiles) {
      return '片区范围过大，未下载地图';
    }
    // Downloads that never finished (stopped, or the app was closed).
    for (final old in existing.where((map) => !map.complete)) {
      await _deleteQuietly(store, old.regionId);
    }
    try {
      await services.warmMapStyle?.call(styleUrl);
    } on Object catch (error) {
      debugPrint('Map style not saved for offline use: $error');
    }

    _setStep(OfflinePrepStep.map);
    try {
      String? problem;
      // MapLibre reports some recoverable network errors as failures; the
      // second try fetches again (tiles still in the ambient cache are
      // quick).
      for (var attempt = 0; attempt < 2 && !_cancelled; attempt += 1) {
        final outcome = await _downloadOnce(
          services: services,
          styleUrl: styleUrl,
          bounds: bounds,
          groupId: groupId,
          tileTemplate: template,
        );
        if (_cancelled) return null;
        final regionId = outcome.regionId;
        if (outcome.problem == null && regionId != null) {
          try {
            await store.markComplete(regionId, tileTemplate: template);
          } on Object catch (error) {
            debugPrint('Offline map not recorded as complete: $error');
            await _deleteQuietly(store, regionId);
            return '地图下载状态无法保存';
          }
          // Replace older downloads of this group.
          for (final old in existing.where((map) => map.complete)) {
            await _deleteQuietly(store, old.regionId);
          }
          return null;
        }
        problem = outcome.problem;
      }
      return _cancelled ? null : problem;
    } finally {
      mapsGeneration += 1;
      notifyListeners();
    }
  }

  Future<({int? regionId, String? problem})> _downloadOnce({
    required OfflinePrepServices services,
    required String styleUrl,
    required OfflineMapBounds bounds,
    required String groupId,
    required String? tileTemplate,
  }) async {
    final store = services.mapStore;
    final cancelSignal = Completer<void>();
    _cancelSignals.add(cancelSignal);
    final done = Completer<String?>();
    final attempt = '${DateTime.now().microsecondsSinceEpoch}';
    int? regionId;
    Timer? watchdog;
    void armWatchdog() {
      watchdog?.cancel();
      watchdog = Timer(services.mapStallTimeout, () {
        if (!done.isCompleted) done.complete('地图下载长时间没有进展，已停止');
      });
    }

    armWatchdog();
    final subscription = store
        .download(
          styleUrl: styleUrl,
          bounds: bounds,
          pixelDensity: services.pixelDensity,
          metadata: OfflineGroupMap.metadata(
            planId: planId,
            groupId: groupId,
            signature: bounds.signature,
            downloadedAt: DateTime.now(),
            tileTemplate: tileTemplate,
            attempt: attempt,
          ),
        )
        .listen(
          (progress) {
            regionId ??= progress.regionId;
            armWatchdog();
            _setStep(OfflinePrepStep.map, progress.fraction);
            if (progress.done && !done.isCompleted) done.complete(null);
          },
          onError: (Object error) {
            debugPrint('Offline map download failed: $error');
            if (!done.isCompleted) done.complete('地图下载失败，请检查网络后重试');
          },
          onDone: () {
            if (!done.isCompleted) done.complete('地图下载未完成');
          },
        );
    unawaited(
      cancelSignal.future.then((_) {
        if (!done.isCompleted) done.complete('已停止');
      }),
    );
    if (_cancelled && !cancelSignal.isCompleted) cancelSignal.complete();
    final problem = await done.future;
    watchdog?.cancel();
    _cancelSignals.remove(cancelSignal);
    // Not awaited: a download stuck without progress may never answer.
    unawaited(subscription.cancel());
    var id = regionId;
    if (problem != null && id == null) {
      // No progress ever named the region (Android reports none until the
      // download moves); find it by this attempt.
      try {
        for (final map in await store.groupMaps()) {
          if (map.attempt == attempt) id = map.regionId;
        }
      } on Object catch (error) {
        debugPrint('Offline maps could not be listed: $error');
      }
    }
    if (problem != null && id != null) {
      // Stops the native download too.
      await _deleteQuietly(store, id);
    }
    return (regionId: id, problem: problem);
  }

  static Future<void> _deleteQuietly(
    OfflineMapStore store,
    int regionId,
  ) async {
    try {
      await store.delete(regionId);
    } on Object catch (error) {
      // Left for the cleanup page.
      debugPrint('Offline map $regionId not deleted: $error');
    }
  }
}
