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

  /// Downloaded for points that have since moved, or another style.
  outdated,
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

  bool get mapTooLarge => tiles > offlineMapMaxTiles;

  int get estimatedMapBytes => tiles * offlineMapEstimatedBytesPerTile;

  /// Everything this device can keep is kept.
  bool get ready =>
      referencesMissing == 0 &&
      (!routesSupported || legsMissing == 0) &&
      (mapState == OfflineMapState.unsupported ||
          mapState == OfflineMapState.ready);
}

/// The status of each ordered group of [plan] (ungrouped points have no
/// itinerary and are left out).
List<GroupOfflineStatus> offlineStatusesFor({
  required PilgrimagePlan plan,
  required RouteLegCache legCache,
  required List<OfflineGroupMap> maps,
  required String? mapStyleUrl,
  required bool mapsSupported,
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
}) {
  final group = groups[index];
  final pairs = routeLegPairs(routeStopsForGroup(groups, index)).toList();
  final bounds = offlineMapBoundsFor([
    for (final point in group.points)
      if (point.hasCoordinate) point.position,
  ]);
  final OfflineMapState mapState;
  if (mapStyleUrl == null || bounds == null) {
    mapState = OfflineMapState.unsupported;
  } else {
    final stored = maps.where(
      (map) => map.planId == plan.id && map.groupId == group.id,
    );
    mapState =
        stored.any(
          (map) =>
              map.signature == bounds.signature && map.styleUrl == mapStyleUrl,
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
    tiles: bounds == null ? 0 : offlineMapTileCount(bounds),
  );
}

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
  });

  final PilgrimageRepository repository;
  final AppSettings settings;
  final ValhallaRouteClient routeClient;
  final RouteLegCache legCache;
  final OfflineMapStore mapStore;
  final double pixelDensity;
}

/// Prepares groups of one plan for offline use, one group and one step at
/// a time. Outlives the sheet that started it.
class OfflinePrepTask extends ChangeNotifier {
  static final _tasks = Expando<Map<String, OfflinePrepTask>>();

  static OfflinePrepTask forPlan(Object repository, String planId) {
    final tasks = _tasks[repository] ??= {};
    return tasks.putIfAbsent(planId, () => OfflinePrepTask(planId: planId));
  }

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

  /// The plan with newly cached images, for open screens to pick up.
  PilgrimagePlan? updatedPlan;

  /// Group maps after the last change, for the sheet to refresh from.
  var mapsGeneration = 0;

  var _cancelled = false;
  Completer<void>? _cancelSignal;
  Future<void> _finished = Future.value();

  bool get isCancelled => _cancelled;
  Future<void> get finished => _finished;

  void cancel() {
    if (!isRunning) return;
    _cancelled = true;
    _cancelSignal?.complete();
    _cancelSignal = null;
    notifyListeners();
  }

  /// Prepares [groupIds] in order; a running task only adds them to the
  /// queue.
  Future<void> prepare(List<String> groupIds, OfflinePrepServices services) {
    if (isRunning) {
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
    _cancelled = false;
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
        errors.remove(id);
        notifyListeners();
        try {
          final problems = await _prepareGroup(id, services);
          if (problems.isNotEmpty) errors[id] = problems.join('；');
        } on Object catch (error) {
          errors[id] = '准备失败：$error';
        }
      }
    } finally {
      isRunning = false;
      groupId = null;
      step = null;
      fraction = null;
      queued = const [];
      notifyListeners();
    }
  }

  void _setStep(OfflinePrepStep value, [double? progress]) {
    step = value;
    fraction = progress;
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
      onPlanUpdated: (updated) {
        updatedPlan = updated;
        notifyListeners();
      },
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
    final existing = (await store.groupMaps())
        .where((map) => map.planId == planId && map.groupId == groupId)
        .toList(growable: false);
    if (existing.any(
      (map) => map.signature == bounds.signature && map.styleUrl == styleUrl,
    )) {
      return null;
    }
    if (offlineMapTileCount(bounds) > offlineMapMaxTiles) {
      return '片区范围过大，未下载地图';
    }
    _setStep(OfflinePrepStep.map, 0);
    final cancelSignal = _cancelSignal = Completer<void>();
    final done = Completer<OfflineMapProgress?>();
    int? regionId;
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
          ),
        )
        .listen(
          (progress) {
            regionId ??= progress.regionId;
            _setStep(OfflinePrepStep.map, progress.fraction);
            if (progress.done && !done.isCompleted) done.complete(progress);
          },
          onError: (Object error) {
            if (!done.isCompleted) done.completeError(error);
          },
          onDone: () {
            if (!done.isCompleted) done.complete(null);
          },
        );
    unawaited(
      cancelSignal.future.then((_) {
        if (!done.isCompleted) done.complete(null);
      }),
    );
    try {
      final result = await done.future;
      if (result == null) {
        // Cancelled, or the download stopped before finishing.
        if (regionId != null) await store.delete(regionId!);
        return _cancelled ? null : '地图下载未完成';
      }
      // Replace older downloads of this group.
      for (final old in existing) {
        await store.delete(old.regionId);
      }
      return null;
    } on Object catch (error) {
      if (regionId != null) {
        try {
          await store.delete(regionId!);
        } on Object {
          // Left for the cleanup page.
        }
      }
      return '地图下载失败：$error';
    } finally {
      // Not awaited: a download stuck without progress may never answer.
      unawaited(subscription.cancel());
      if (identical(_cancelSignal, cancelSignal)) _cancelSignal = null;
      mapsGeneration += 1;
      notifyListeners();
    }
  }
}
