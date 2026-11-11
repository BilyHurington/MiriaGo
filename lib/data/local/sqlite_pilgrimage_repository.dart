import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'dart:convert';
import 'package:latlong2/latlong.dart';

import '../../plan/pilgrimage_models.dart';
import '../../plan/plan_order.dart';
import '../anitabi_image_url.dart';
import '../anitabi_service_config.dart';
import '../app_managed_file_paths_stub.dart'
    if (dart.library.io) '../app_managed_file_paths_io.dart';
import '../pilgrimage_repository.dart';
import '../sample_pilgrimage_repository.dart';
import '../valhalla_service_config.dart';
import 'app_database.dart';
import 'database_connection/stub_connection.dart'
    if (dart.library.io) 'database_connection/native_connection.dart';

class SqlitePilgrimageRepository implements PilgrimageRepository {
  SqlitePilgrimageRepository({
    AppDatabase? database,
    this.managedPathRepairForTesting,
  }) : _database = database ?? AppDatabase(openConnection());

  final AppDatabase _database;

  /// Replaces the managed-path repair run in tests.
  @visibleForTesting
  final Future<void> Function()? managedPathRepairForTesting;

  /// Shared managed-path repair run. Concurrent callers await the same run;
  /// it is cleared on failure so a later call retries the repair.
  Future<void>? _managedPathRepair;

  @override
  Future<List<PilgrimagePlan>> loadPlans() async {
    await _seedIfNeeded();
    await _repairManagedFilePathsIfNeeded();
    final planRows =
        await (_database.select(_database.plans)..orderBy([
              (table) => OrderingTerm.asc(table.orderIndex),
              (table) => OrderingTerm.asc(table.createdAt),
              (table) => OrderingTerm.asc(table.id),
            ]))
            .get();

    return Future.wait(planRows.map(_loadPlanWithCurrentTargetRepair));
  }

  @override
  Future<PilgrimagePlan> loadActivePlan() async {
    await _seedIfNeeded();
    await _repairManagedFilePathsIfNeeded();
    final activePlan =
        await (_database.select(_database.plans)
              ..where((table) => table.active.equals(true))
              ..limit(1))
            .getSingleOrNull();
    if (activePlan != null) {
      return _loadPlanWithCurrentTargetRepair(activePlan);
    }
    var fallbackPlan = await _firstPlanRowInOrder();
    if (fallbackPlan == null) {
      // Every plan was removed after the initial seed check; reseed the same
      // way a fresh database is seeded so there is always a plan to show.
      await _seedIfNeeded();
      fallbackPlan = await _firstPlanRowInOrder();
    }
    if (fallbackPlan == null) {
      throw StateError('No pilgrimage plan is available.');
    }
    return _loadPlanWithCurrentTargetRepair(fallbackPlan);
  }

  Future<Plan?> _firstPlanRowInOrder() {
    return (_database.select(_database.plans)
          ..orderBy([
            (table) => OrderingTerm.asc(table.orderIndex),
            (table) => OrderingTerm.asc(table.createdAt),
            (table) => OrderingTerm.asc(table.id),
          ])
          ..limit(1))
        .getSingleOrNull();
  }

  @override
  Future<AppSettings> loadAppSettings() async {
    final row =
        await (_database.select(_database.appSettingsEntries)
              ..where((table) => table.id.equals('default'))
              ..limit(1))
            .getSingleOrNull();
    if (row == null) {
      return const AppSettings();
    }

    return AppSettings(
      uiScale: row.uiScale.clamp(0.8, 1.0),
      fontScale: row.fontScale.clamp(0.7, 1.4),
      themeMode: _themeModeFromName(row.themeMode),
      cameraCaptureAspectRatio: _cameraAspectRatioFromName(
        row.cameraCaptureAspectRatio,
      ),
      cameraFallbackAspectRatio: _fallbackCameraAspectRatioFromName(
        row.cameraAspectRatio,
      ),
      cameraMinZoom: row.cameraMinZoom.clamp(0.1, 20.0),
      cameraMaxZoom: row.cameraMaxZoom.clamp(1.0, 20.0),
      cameraGridEnabled: row.cameraGridEnabled,
      cameraDiagonalsEnabled: row.cameraDiagonalsEnabled,
      mapShowPlanRoute: row.mapShowPlanRoute,
      referenceImageScale: row.referenceImageScale.clamp(0.8, 1.0),
      photoLocationStrategy: _photoLocationStrategyFromName(
        row.photoLocationStrategy,
      ),
      nearestAssignDistanceMeters: row.nearestAssignDistanceMeters.clamp(
        50.0,
        5000.0,
      ),
      themePalette: _themePaletteFromName(row.themePalette),
      mapTileProvider: _mapTileProviderFromName(row.mapTileProvider),
      openFreeMapStyle: _openFreeMapStyleFromName(row.openFreeMapStyle),
      anitabiImageSource: _anitabiImageSourceFromName(row.anitabiImageSource),
      anitabiSiteBaseUrl: normalizeAnitabiBaseUrl(
        row.anitabiSiteBaseUrl,
        fallback: defaultAnitabiSiteBaseUrl,
      ),
      anitabiStaticDataBaseUrl: normalizeAnitabiBaseUrl(
        row.anitabiStaticDataBaseUrl,
        fallback: defaultAnitabiStaticDataBaseUrl,
      ),
      anitabiApiBaseUrl: normalizeAnitabiBaseUrl(
        row.anitabiApiBaseUrl,
        fallback: defaultAnitabiApiBaseUrl,
      ),
      anitabiOfficialImageBaseUrl: normalizeAnitabiBaseUrl(
        row.anitabiOfficialImageBaseUrl,
        fallback: defaultAnitabiOfficialImageBaseUrl,
      ),
      anitabiMirrorImageBaseUrl: normalizeAnitabiBaseUrl(
        row.anitabiMirrorImageBaseUrl,
        fallback: defaultAnitabiMirrorImageBaseUrl,
      ),
      navigationApp: _navigationAppFromName(row.navigationApp),
      valhallaBaseUrl: normalizeValhallaBaseUrl(row.valhallaBaseUrl),
      customXyzTileUrl: row.customXyzTileUrl,
      customMapLibreStyleUrl: row.customMapLibreStyleUrl,
      saveVisitPhotoToGallery: row.saveVisitPhotoToGallery,
      autoSaveComparisonToGallery: row.autoSaveComparisonToGallery,
      comparisonShowPilgrimName: row.comparisonShowPilgrimName,
      comparisonPilgrimName: row.comparisonPilgrimName,
      comparisonExportConfigJson: row.comparisonExportConfigJson,
      anitabiRemoteStateJson: row.anitabiRemoteStateJson,
      routePlannerSkillTipShown: row.routePlannerSkillTipShown,
      routePlannerSkillPromotionDismissed:
          row.routePlannerSkillPromotionDismissed,
      hideImportedPointsOnImportMap: row.hideImportedPointsOnImportMap,
      mapShowThumbnailMarkers: row.mapShowThumbnailMarkers,
      mapShowGroupAreas: row.mapShowGroupAreas,
      importMapShowThumbnailMarkers: row.importMapShowThumbnailMarkers,
      importMapShowGroupAreas: row.importMapShowGroupAreas,
      recordCompareMode: RecordCompareMode.values.firstWhere(
        (value) => value.name == row.recordCompareMode,
        orElse: () => RecordCompareMode.stacked,
      ),
      comparisonExportConfigMigrated: row.comparisonExportConfigMigrated,
      customThemeColorName: row.customThemeColorName,
      customThemeColorValue: row.customThemeColorValue,
      customThemeColors: _customThemeColorsFromJson(row.customThemeColorsJson),
      customCameraAspectRatioWidth: row.customCameraAspectRatioWidth.clamp(
        0.1,
        99.0,
      ),
      customCameraAspectRatioHeight: row.customCameraAspectRatioHeight.clamp(
        0.1,
        99.0,
      ),
      mapThumbnailVisibleThreshold: row.mapThumbnailVisibleThreshold.clamp(
        0,
        200,
      ),
      mapThumbnailConcurrentLoads: row.mapThumbnailConcurrentLoads.clamp(1, 30),
      showPlanGroupProgress: row.showPlanGroupProgress,
      dismissPlanActionsOnOutsideTap: row.dismissPlanActionsOnOutsideTap,
      hideCompletedPointsOnMap: row.hideCompletedPointsOnMap,
      mapMarkerClusteringEnabled: row.mapMarkerClusteringEnabled,
      mapMarkerClusterRadius: row.mapMarkerClusterRadius.clamp(32, 120),
      mapMarkerClusterMaxZoom: row.mapMarkerClusterMaxZoom.clamp(10, 22),
      mapGroupAreaRadiusMeters: row.mapGroupAreaRadiusMeters.clamp(25, 500),
      mapMarkerScale: row.mapMarkerScale.clamp(0.6, 1.2),
      mapMaxZoom: row.mapMaxZoom.clamp(16, 24),
      mapAppearance: MapAppearance.values.firstWhere(
        (value) => value.name == row.mapAppearance,
        orElse: () => MapAppearance.automatic,
      ),
      continuousMapLocation: row.continuousMapLocation,
    );
  }

  @override
  Future<List<PilgrimageVisitRecord>> loadVisitRecords(String planId) async {
    await _seedIfNeeded();
    await _repairManagedFilePathsIfNeeded();
    final rows =
        await (_database.select(_database.visitRecords)
              ..where((table) => table.planId.equals(planId))
              // Stable tie-break shared with compareVisitRecordsNewestFirst.
              ..orderBy([
                (table) => OrderingTerm.desc(table.capturedAt),
                (table) => OrderingTerm.desc(table.id),
              ]))
            .get();
    return rows.map(_visitRecordFromRow).toList(growable: false);
  }

  @override
  Future<void> setActivePlan(String id) async {
    await _database.transaction(() async {
      final exists =
          await (_database.select(_database.plans)
                ..where((table) => table.id.equals(id))
                ..limit(1))
              .getSingleOrNull();
      if (exists == null) {
        throw ArgumentError.value(id, 'id', 'Plan does not exist.');
      }
      await _database
          .update(_database.plans)
          .write(const PlansCompanion(active: Value(false)));
      await (_database.update(_database.plans)
            ..where((table) => table.id.equals(id)))
          .write(const PlansCompanion(active: Value(true)));
    });
  }

  @override
  Future<void> reorderPlans({required List<String> orderedPlanIds}) async {
    final rows = await _database.select(_database.plans).get();
    final currentIds = rows.map((row) => row.id).toSet();
    final orderedIds = orderedPlanIds.toSet();
    if (orderedPlanIds.length != rows.length ||
        orderedIds.length != orderedPlanIds.length ||
        !orderedIds.containsAll(currentIds)) {
      throw ArgumentError.value(
        orderedPlanIds,
        'orderedPlanIds',
        'Plan order must contain every existing plan exactly once.',
      );
    }

    await _database.transaction(() async {
      for (var index = 0; index < orderedPlanIds.length; index += 1) {
        await (_database.update(_database.plans)
              ..where((table) => table.id.equals(orderedPlanIds[index])))
            .write(PlansCompanion(orderIndex: Value(index)));
      }
    });
  }

  @override
  Future<PilgrimagePlan> createPlan({
    required String name,
    required String area,
  }) async {
    final now = DateTime.now();
    final plan = PilgrimagePlan(
      id: 'local-${now.microsecondsSinceEpoch}',
      name: name,
      area: area,
      works: const [],
      points: const [],
      createdAt: now,
      updatedAt: now,
    );
    await _database.transaction(() async {
      await _database
          .update(_database.plans)
          .write(const PlansCompanion(active: Value(false)));
      await _insertPlan(plan, active: true);
    });
    return plan;
  }

  @override
  Future<PilgrimagePlan> importPlanPackage({
    required PilgrimagePlan plan,
    required List<PilgrimageVisitRecord> visitRecords,
  }) async {
    final now = DateTime.now();
    final importedId = 'imported-${now.microsecondsSinceEpoch}';
    final idPrefix = '$importedId-';
    final workIdMap = {
      for (final work in plan.works) work.id: '$idPrefix${work.id}',
    };
    final pointIdMap = {
      for (final point in plan.points) point.id: '$idPrefix${point.id}',
    };
    final groupIdMap = {
      for (final group in plan.groups) group.id: '$idPrefix${group.id}',
    };
    final importedCurrentPointId = plan.currentPointId;
    final currentPointCanBeRestored =
        importedCurrentPointId != null &&
        !plan.completedPointIds.contains(importedCurrentPointId) &&
        plan.points.any(
          (point) => point.id == importedCurrentPointId && point.hasCoordinate,
        );
    final existingNames = (await _database.select(_database.plans).get())
        .map((plan) => plan.name)
        .toSet();
    final importedPlan = plan.copyWith(
      id: importedId,
      name: _uniquePlanName(plan.name, existingNames),
      works: _remapWorks(plan.works, workIdMap),
      groups: _remapGroups(plan.groups, groupIdMap, pointIdMap),
      points: _remapPoints(plan.points, workIdMap, pointIdMap, groupIdMap),
      createdAt: now,
      updatedAt: now,
      currentPointId: currentPointCanBeRestored
          ? pointIdMap[importedCurrentPointId]
          : null,
      currentGroupId: plan.currentGroupId == null
          ? null
          : groupIdMap[plan.currentGroupId],
      completedPointIds: {
        for (final pointId in plan.completedPointIds)
          if (pointIdMap[pointId] != null) pointIdMap[pointId]!,
      },
    );

    await _database.transaction(() async {
      await _database
          .update(_database.plans)
          .write(const PlansCompanion(active: Value(false)));
      await _insertPlan(importedPlan, active: true);

      for (final record in visitRecords) {
        await _database
            .into(_database.visitRecords)
            .insert(
              VisitRecordsCompanion.insert(
                id: _importedRecordId(record.id, now),
                planId: importedId,
                pointId: pointIdMap[record.pointId] ?? record.pointId,
                workId: workIdMap[record.workId] ?? record.workId,
                workTitle: Value(record.workTitle),
                workSubtitle: Value(record.workSubtitle),
                pointName: Value(record.pointName),
                pointSubtitle: Value(record.pointSubtitle),
                photoPath: record.photoPath,
                originalPhotoPath: Value(record.originalPhotoPath),
                gradedPhotoPath: Value(record.gradedPhotoPath),
                colorGradingMode: Value(record.colorGradingMode),
                colorGradingParamsJson: Value(record.colorGradingParamsJson),
                colorGradingIntensity: Value(record.colorGradingIntensity),
                referenceImagePath: Value(record.referenceImagePath),
                referenceImageUrl: Value(
                  _canonicalReferenceUrl(record.referenceImageUrl),
                ),
                referenceMode: record.referenceMode,
                capturedAt: record.capturedAt,
              ),
            );
      }
    });

    return _planFromRow(await _planRowById(importedId));
  }

  @override
  Future<PilgrimagePlan> renamePlan({
    required String planId,
    required String name,
  }) async {
    final plan = await _planFromRow(await _planRowById(planId));
    return updatePlanInfo(planId: planId, name: name, area: plan.area);
  }

  @override
  Future<PilgrimagePlan> updatePlanInfo({
    required String planId,
    required String name,
    required String area,
  }) async {
    await (_database.update(
      _database.plans,
    )..where((table) => table.id.equals(planId))).write(
      PlansCompanion(
        name: Value(name),
        area: Value(area),
        updatedAt: Value(DateTime.now()),
      ),
    );
    return _planFromRow(await _planRowById(planId));
  }

  @override
  Future<PilgrimagePlan> updatePlanMemo({
    required String planId,
    required String memo,
  }) async {
    await (_database.update(
      _database.plans,
    )..where((table) => table.id.equals(planId))).write(
      PlansCompanion(memo: Value(memo), updatedAt: Value(DateTime.now())),
    );
    return _planFromRow(await _planRowById(planId));
  }

  @override
  Future<PilgrimagePlan> addPointToPlan({
    required String planId,
    required PilgrimagePoint point,
  }) async {
    return addPointsToPlan(planId: planId, points: [point]);
  }

  @override
  Future<PilgrimagePlan> addPointsToPlan({
    required String planId,
    required List<PilgrimagePoint> points,
  }) async {
    await _database.transaction(() async {
      await _planRowById(planId);
      final uniquePoints = <PilgrimagePoint>[];
      final incomingStorageIds = <String>{};
      for (final point in points) {
        final storageId = _storageId(planId, point.id);
        if (incomingStorageIds.add(storageId)) {
          uniquePoints.add(point);
        }
      }
      if (uniquePoints.isEmpty) {
        return;
      }

      final existingPointIds =
          await (_database.selectOnly(_database.points)
                ..addColumns([_database.points.id])
                ..where(
                  _database.points.planId.equals(planId) &
                      _database.points.id.isIn(incomingStorageIds),
                ))
              .map((row) => row.read(_database.points.id)!)
              .get();
      final existingPointIdSet = existingPointIds.toSet();
      final newPoints = uniquePoints
          .where(
            (point) =>
                !existingPointIdSet.contains(_storageId(planId, point.id)),
          )
          .toList(growable: false);
      if (newPoints.isEmpty) {
        return;
      }

      final lastPoint =
          await (_database.select(_database.points)
                ..where((table) => table.planId.equals(planId))
                ..orderBy([(table) => OrderingTerm.desc(table.sortOrder)])
                ..limit(1))
              .getSingleOrNull();
      var nextSortOrder = (lastPoint?.sortOrder ?? -1) + 1;
      final hadCurrentPoint = await _hasCurrentPoint(planId);
      for (final point in newPoints) {
        await _upsertWork(planId: planId, work: point.work);
        await _database
            .into(_database.points)
            .insert(
              _pointCompanion(
                planId: planId,
                point: point,
                sortOrder: nextSortOrder++,
              ),
            );
      }
      if (!hadCurrentPoint) {
        await _setFirstPendingPointCurrent(planId);
      }
      await _touchPlan(planId);
    });
    return _planFromRow(await _planRowById(planId));
  }

  @override
  Future<PilgrimagePlan> updatePointInPlan({
    required String planId,
    required PilgrimagePoint point,
  }) async {
    final storagePointId = _storageId(planId, point.id);
    await _database.transaction(() async {
      final existing =
          await (_database.select(_database.points)
                ..where(
                  (table) =>
                      table.planId.equals(planId) &
                      table.id.equals(storagePointId),
                )
                ..limit(1))
              .getSingleOrNull();
      if (existing == null) {
        throw ArgumentError.value(
          point.id,
          'point.id',
          'Point does not exist.',
        );
      }

      await _upsertWork(planId: planId, work: point.work);
      await (_database.update(_database.points)..where(
            (table) =>
                table.planId.equals(planId) & table.id.equals(storagePointId),
          ))
          .write(
            PointsCompanion(
              workId: Value(_storageId(planId, point.work.id)),
              name: Value(point.name),
              subtitle: Value(point.subtitle),
              latitude: Value(point.position.latitude),
              longitude: Value(point.position.longitude),
              episodeLabel: Value(point.episodeLabel),
              referenceLabel: Value(point.referenceLabel),
              source: Value(point.source.name),
              sourceId: Value(point.sourceId),
              referenceImageUrl: Value(
                _canonicalReferenceUrl(point.referenceImageUrl),
              ),
              referenceThumbnailPath: Value(point.referenceThumbnailPath),
              referenceFullImagePath: Value(point.referenceFullImagePath),
              sourceUrl: Value(point.sourceUrl),
              note: Value(point.note),
            ),
          );
      if (point.hasCoordinate) {
        // Keep the stored copy of a linked group key point in sync.
        await (_database.update(_database.planGroups)..where(
              (table) =>
                  table.planId.equals(planId) &
                  table.anchorPointId.equals(storagePointId),
            ))
            .write(
              PlanGroupsCompanion(
                anchorLatitude: Value(point.position.latitude),
                anchorLongitude: Value(point.position.longitude),
              ),
            );
      }
      await _touchPlan(planId);
    });
    return _planFromRow(await _planRowById(planId));
  }

  @override
  Future<PilgrimagePlan> updatePointImageCache({
    required String planId,
    required String pointId,
    String? referenceThumbnailPath,
    String? referenceFullImagePath,
  }) async {
    return updatePointImageCaches(
      planId: planId,
      updatesByPointId: {
        pointId: PointImageCacheUpdate(
          referenceThumbnailPath: referenceThumbnailPath,
          referenceFullImagePath: referenceFullImagePath,
        ),
      },
    );
  }

  @override
  Future<PilgrimagePlan> updatePointImageCaches({
    required String planId,
    required Map<String, PointImageCacheUpdate> updatesByPointId,
  }) async {
    if (updatesByPointId.isEmpty) {
      return _planFromRow(await _planRowById(planId));
    }

    await _database.transaction(() async {
      for (final entry in updatesByPointId.entries) {
        final storagePointId = _storageId(planId, entry.key);
        await (_database.update(_database.points)..where(
              (table) =>
                  table.planId.equals(planId) &
                  table.id.equals(storagePointId) &
                  (entry.value.expectedReferenceImageUrl == null
                      ? const Constant(true)
                      : table.referenceImageUrl.equals(
                          entry.value.expectedReferenceImageUrl!,
                        )),
            ))
            .write(
              PointsCompanion(
                referenceThumbnailPath: entry.value.preserveThumbnailPath
                    ? const Value.absent()
                    : Value(entry.value.referenceThumbnailPath),
                referenceFullImagePath: entry.value.preserveFullImagePath
                    ? const Value.absent()
                    : Value(entry.value.referenceFullImagePath),
              ),
            );
      }
      await _touchPlan(planId);
    });
    return _planFromRow(await _planRowById(planId));
  }

  @override
  Future<PilgrimagePlan> addWorkToPlan({
    required String planId,
    required PilgrimageWork work,
  }) async {
    await _database.transaction(() async {
      await _upsertWork(planId: planId, work: work);
      await _touchPlan(planId);
    });
    return _planFromRow(await _planRowById(planId));
  }

  @override
  Future<PilgrimageWork?> fillMissingWorkFieldsIfPresent({
    required String planId,
    required PilgrimageWork work,
  }) {
    return _database.transaction(() async {
      final existing =
          await (_database.select(_database.works)..where(
                (table) =>
                    table.id.equals(_storageId(planId, work.id)) &
                    table.planId.equals(planId),
              ))
              .getSingleOrNull();
      if (existing == null) {
        return null;
      }
      return _fillStoredWork(planId: planId, existing: existing, work: work);
    });
  }

  @override
  Future<PilgrimagePlan> createPlanGroup({
    required String planId,
    required PilgrimagePlanGroup group,
  }) async {
    await _insertPilgrimagePlanGroup(planId: planId, group: group);
    await _touchPlan(planId);
    return _planFromRow(await _planRowById(planId));
  }

  @override
  Future<PilgrimagePlan> renamePlanGroup({
    required String planId,
    required String groupId,
    required String name,
  }) async {
    await (_database.update(_database.planGroups)..where(
          (table) => table.planId.equals(planId) & table.id.equals(groupId),
        ))
        .write(PlanGroupsCompanion(name: Value(name)));
    await _touchPlan(planId);
    return _planFromRow(await _planRowById(planId));
  }

  @override
  Future<PilgrimagePlan> updatePlanGroup({
    required String planId,
    required PilgrimagePlanGroup group,
  }) async {
    await (_database.update(_database.planGroups)..where(
          (table) => table.planId.equals(planId) & table.id.equals(group.id),
        ))
        .write(
          PlanGroupsCompanion(
            name: Value(group.name),
            orderIndex: Value(group.orderIndex),
            orderMode: Value(group.orderMode.name),
            anchorName: Value(group.anchorName),
            anchorLatitude: Value(group.anchorLatitude),
            anchorLongitude: Value(group.anchorLongitude),
            anchorPointId: Value(
              group.anchorPointId == null
                  ? null
                  : _storageId(planId, group.anchorPointId!),
            ),
            note: Value(group.note),
          ),
        );
    await _touchPlan(planId);
    return _planFromRow(await _planRowById(planId));
  }

  @override
  Future<PilgrimagePlan> deletePlanGroup({
    required String planId,
    required String groupId,
  }) async {
    await _database.transaction(() async {
      await (_database.update(_database.points)..where(
            (table) =>
                table.planId.equals(planId) & table.groupId.equals(groupId),
          ))
          .write(
            const PointsCompanion(
              groupId: Value(null),
              groupOrderIndex: Value(null),
            ),
          );
      await (_database.update(_database.plans)..where(
            (table) =>
                table.id.equals(planId) & table.currentGroupId.equals(groupId),
          ))
          .write(const PlansCompanion(currentGroupId: Value(null)));
      await (_database.delete(_database.planGroups)..where(
            (table) => table.planId.equals(planId) & table.id.equals(groupId),
          ))
          .go();
      await _touchPlan(planId);
    });
    return _planFromRow(await _planRowById(planId));
  }

  @override
  Future<PilgrimagePlan> movePointsToGroup({
    required String planId,
    required Set<String> pointIds,
    required String? groupId,
  }) async {
    if (pointIds.isEmpty) {
      return _planFromRow(await _planRowById(planId));
    }

    await _database.transaction(() async {
      await _movePointsToGroupInTransaction(
        planId: planId,
        pointIds: pointIds,
        groupId: groupId,
      );
      await _touchPlan(planId);
    });
    return _planFromRow(await _planRowById(planId));
  }

  @override
  Future<PilgrimagePlan> reorderGroups({
    required String planId,
    required List<String> orderedGroupIds,
  }) async {
    await _database.transaction(() async {
      final groupIds =
          (await (_database.select(
                _database.planGroups,
              )..where((table) => table.planId.equals(planId))).get())
              .map((group) => group.id)
              .toSet();
      final orderedIds = orderedGroupIds.toSet();
      if (orderedGroupIds.length != groupIds.length ||
          orderedIds.length != orderedGroupIds.length ||
          !orderedIds.containsAll(groupIds)) {
        throw ArgumentError.value(
          orderedGroupIds,
          'orderedGroupIds',
          'Group order must contain every group of the plan exactly once.',
        );
      }
      for (var index = 0; index < orderedGroupIds.length; index += 1) {
        await (_database.update(_database.planGroups)..where(
              (table) =>
                  table.planId.equals(planId) &
                  table.id.equals(orderedGroupIds[index]),
            ))
            .write(PlanGroupsCompanion(orderIndex: Value(index)));
      }
      await _touchPlan(planId);
    });
    return _planFromRow(await _planRowById(planId));
  }

  @override
  Future<PilgrimagePlan> assignPointsToGroups({
    required String planId,
    required Map<String, String?> groupIdsByPointId,
  }) async {
    if (groupIdsByPointId.isEmpty) {
      return _planFromRow(await _planRowById(planId));
    }

    await _database.transaction(() async {
      final groupIds =
          (await (_database.select(
                _database.planGroups,
              )..where((table) => table.planId.equals(planId))).get())
              .map((group) => group.id)
              .toSet();
      for (final groupId in groupIdsByPointId.values) {
        if (groupId != null && !groupIds.contains(groupId)) {
          throw ArgumentError.value(
            groupId,
            'groupId',
            'Group does not exist.',
          );
        }
      }
      for (final entry in pointIdsByTargetGroup(groupIdsByPointId).entries) {
        await _movePointsToGroupInTransaction(
          planId: planId,
          pointIds: entry.value,
          groupId: entry.key,
        );
      }
      await _touchPlan(planId);
    });
    return _planFromRow(await _planRowById(planId));
  }

  /// Appends [pointIds] (in plan order) to [groupId]; callers own the
  /// transaction.
  Future<void> _movePointsToGroupInTransaction({
    required String planId,
    required Set<String> pointIds,
    required String? groupId,
  }) async {
    final storagePointIds = _storageIds(planId, pointIds);
    final movingPoints =
        await (_database.select(_database.points)
              ..where(
                (table) =>
                    table.planId.equals(planId) &
                    table.id.isIn(storagePointIds),
              )
              ..orderBy([(table) => OrderingTerm.asc(table.sortOrder)]))
            .get();
    var nextGroupOrderIndex = 0;
    if (groupId != null) {
      final targetGroupPoints =
          await (_database.select(_database.points)..where(
                (table) =>
                    table.planId.equals(planId) & table.groupId.equals(groupId),
              ))
              .get();
      nextGroupOrderIndex =
          targetGroupPoints
              .where((point) => !storagePointIds.contains(point.id))
              .fold<int>(
                -1,
                (maxOrder, point) => (point.groupOrderIndex ?? -1) > maxOrder
                    ? point.groupOrderIndex!
                    : maxOrder,
              ) +
          1;
    }
    for (final point in movingPoints) {
      await (_database.update(_database.points)..where(
            (table) => table.planId.equals(planId) & table.id.equals(point.id),
          ))
          .write(
            PointsCompanion(
              groupId: Value(groupId),
              groupOrderIndex: Value(
                groupId == null ? null : nextGroupOrderIndex++,
              ),
            ),
          );
    }
  }

  @override
  Future<PilgrimagePlan> deleteWorkFromPlan({
    required String planId,
    required String workId,
  }) async {
    final storageWorkId = _storageId(planId, workId);
    await _database.transaction(() async {
      final previousCurrentPoint = await _currentPointModel(planId);
      final pointRows =
          await (_database.select(_database.points)..where(
                (table) =>
                    table.planId.equals(planId) &
                    table.workId.equals(storageWorkId),
              ))
              .get();
      final pointIds = pointRows.map((point) => point.id).toSet();
      final deletedCurrentPoint = pointRows.any((point) => point.isCurrent);

      if (pointIds.isNotEmpty) {
        await (_database.delete(_database.points)..where(
              (table) =>
                  table.planId.equals(planId) &
                  table.workId.equals(storageWorkId),
            ))
            .go();
      }

      await (_database.delete(_database.works)..where(
            (table) =>
                table.planId.equals(planId) & table.id.equals(storageWorkId),
          ))
          .go();

      if (deletedCurrentPoint) {
        await _setFirstPendingPointCurrent(planId, after: previousCurrentPoint);
      }
      await _touchPlan(planId);
    });

    return _planFromRow(await _planRowById(planId));
  }

  @override
  Future<void> setCurrentPoint({
    required String planId,
    required String pointId,
  }) async {
    final storagePointId = _storageId(planId, pointId);
    await _database.transaction(() async {
      final target =
          await (_database.select(_database.points)
                ..where(
                  (table) =>
                      table.planId.equals(planId) &
                      table.id.equals(storagePointId),
                )
                ..limit(1))
              .getSingleOrNull();
      if (target == null ||
          PilgrimagePoint.isPendingPosition(
            LatLng(target.latitude, target.longitude),
          )) {
        return;
      }
      await _clearCurrentPoint(planId);
      await (_database.update(_database.points)..where(
            (table) =>
                table.planId.equals(planId) & table.id.equals(storagePointId),
          ))
          .write(
            const PointsCompanion(
              isCurrent: Value(true),
              completedAt: Value(null),
            ),
          );
      await _touchPlan(planId);
    });
  }

  @override
  Future<void> setCurrentGroup({
    required String planId,
    required String? groupId,
  }) async {
    await _database.transaction(() async {
      await (_database.update(_database.plans)
            ..where((table) => table.id.equals(planId)))
          .write(PlansCompanion(currentGroupId: Value(groupId)));
      await _touchPlan(planId);
    });
  }

  @override
  Future<void> completePoint({
    required String planId,
    required String pointId,
    required String? nextCurrentPointId,
  }) async {
    final storagePointId = _storageId(planId, pointId);
    final storageNextCurrentPointId = nextCurrentPointId == null
        ? null
        : _storageId(planId, nextCurrentPointId);
    await _database.transaction(() async {
      await _clearCurrentPoint(planId);
      await (_database.update(_database.points)..where(
            (table) =>
                table.planId.equals(planId) & table.id.equals(storagePointId),
          ))
          .write(
            PointsCompanion(
              isCurrent: const Value(false),
              completedAt: Value(DateTime.now()),
            ),
          );

      if (storageNextCurrentPointId != null) {
        await (_database.update(_database.points)..where(
              (table) =>
                  table.planId.equals(planId) &
                  table.id.equals(storageNextCurrentPointId) &
                  (table.latitude.equals(-90) & table.longitude.equals(0))
                      .not(),
            ))
            .write(const PointsCompanion(isCurrent: Value(true)));
      }

      await _touchPlan(planId);
    });
  }

  @override
  Future<void> completePoints({
    required String planId,
    required Set<String> pointIds,
  }) async {
    if (pointIds.isEmpty) {
      return;
    }

    final storagePointIds = _storageIds(planId, pointIds);
    await _database.transaction(() async {
      final previousCurrentPoint = await _currentPointModel(planId);
      final completedCurrentPoint =
          await (_database.select(_database.points)
                ..where(
                  (table) =>
                      table.planId.equals(planId) &
                      table.id.isIn(storagePointIds) &
                      table.isCurrent.equals(true),
                )
                ..limit(1))
              .getSingleOrNull() !=
          null;

      await (_database.update(_database.points)..where(
            (table) =>
                table.planId.equals(planId) & table.id.isIn(storagePointIds),
          ))
          .write(
            PointsCompanion(
              isCurrent: const Value(false),
              completedAt: Value(DateTime.now()),
            ),
          );

      if (completedCurrentPoint) {
        await _setFirstPendingPointCurrent(planId, after: previousCurrentPoint);
      }

      await _touchPlan(planId);
    });
  }

  @override
  Future<void> reopenPoint({
    required String planId,
    required String pointId,
  }) async {
    final storagePointId = _storageId(planId, pointId);
    await _database.transaction(() async {
      final point =
          await (_database.select(_database.points)
                ..where(
                  (table) =>
                      table.planId.equals(planId) &
                      table.id.equals(storagePointId),
                )
                ..limit(1))
              .getSingleOrNull();
      if (point == null) {
        return;
      }
      await (_database.update(_database.points)..where(
            (table) =>
                table.planId.equals(planId) & table.id.equals(storagePointId),
          ))
          .write(const PointsCompanion(completedAt: Value(null)));
      if (!PilgrimagePoint.isPendingPosition(
        LatLng(point.latitude, point.longitude),
      )) {
        await _clearCurrentPoint(planId);
        await (_database.update(_database.points)..where(
              (table) =>
                  table.planId.equals(planId) & table.id.equals(storagePointId),
            ))
            .write(const PointsCompanion(isCurrent: Value(true)));
      }
      await _touchPlan(planId);
    });
  }

  @override
  Future<void> reopenPoints({
    required String planId,
    required Set<String> pointIds,
  }) async {
    if (pointIds.isEmpty) {
      return;
    }

    final storagePointIds = _storageIds(planId, pointIds);
    await _database.transaction(() async {
      await (_database.update(_database.points)..where(
            (table) =>
                table.planId.equals(planId) & table.id.isIn(storagePointIds),
          ))
          .write(
            const PointsCompanion(
              isCurrent: Value(false),
              completedAt: Value(null),
            ),
          );

      final firstSelectedPoint =
          await (_database.select(_database.points)
                ..where(
                  (table) =>
                      table.planId.equals(planId) &
                      table.id.isIn(storagePointIds) &
                      (table.latitude.equals(-90) & table.longitude.equals(0))
                          .not(),
                )
                ..orderBy([(table) => OrderingTerm.asc(table.sortOrder)])
                ..limit(1))
              .getSingleOrNull();
      if (firstSelectedPoint != null) {
        await _clearCurrentPoint(planId);
        await (_database.update(_database.points)..where(
              (table) =>
                  table.planId.equals(planId) &
                  table.id.equals(firstSelectedPoint.id),
            ))
            .write(const PointsCompanion(isCurrent: Value(true)));
      }

      await _touchPlan(planId);
    });
  }

  @override
  Future<PilgrimageVisitRecord> createVisitRecord({
    required String planId,
    required String pointId,
    required String workId,
    String? workTitle,
    String? workSubtitle,
    String? pointName,
    String? pointSubtitle,
    required String photoPath,
    String? referenceImagePath,
    String? referenceImageUrl,
    required String referenceMode,
    DateTime? capturedAt,
  }) async {
    final now = DateTime.now();
    final recordCapturedAt = capturedAt ?? now;
    final record = PilgrimageVisitRecord(
      id: 'record-${now.microsecondsSinceEpoch}',
      planId: planId,
      pointId: pointId,
      workId: workId,
      workTitle: workTitle,
      workSubtitle: workSubtitle,
      pointName: pointName,
      pointSubtitle: pointSubtitle,
      photoPath: photoPath,
      referenceImagePath: referenceImagePath,
      referenceImageUrl: _canonicalReferenceUrl(referenceImageUrl),
      referenceMode: referenceMode,
      capturedAt: recordCapturedAt,
    );
    Object? writeFailure;
    try {
      await _database.transaction(() async {
        try {
          await _database
              .into(_database.visitRecords)
              .insert(
                VisitRecordsCompanion.insert(
                  id: record.id,
                  planId: record.planId,
                  pointId: record.pointId,
                  workId: record.workId,
                  workTitle: Value(record.workTitle),
                  workSubtitle: Value(record.workSubtitle),
                  pointName: Value(record.pointName),
                  pointSubtitle: Value(record.pointSubtitle),
                  photoPath: record.photoPath,
                  originalPhotoPath: Value(record.originalPhotoPath),
                  gradedPhotoPath: Value(record.gradedPhotoPath),
                  colorGradingMode: Value(record.colorGradingMode),
                  colorGradingParamsJson: Value(record.colorGradingParamsJson),
                  colorGradingIntensity: Value(record.colorGradingIntensity),
                  referenceImagePath: Value(record.referenceImagePath),
                  referenceImageUrl: Value(
                    _canonicalReferenceUrl(record.referenceImageUrl),
                  ),
                  referenceMode: record.referenceMode,
                  capturedAt: record.capturedAt,
                ),
              );
          await _touchPlan(planId);
        } catch (error) {
          writeFailure = error;
          rethrow;
        }
      }, requireNew: true);
    } catch (error, stack) {
      // Drift rethrows the action error only after rollback succeeds. Rollback
      // failure is a distinct CouldNotRollBackException; keep that uncertain.
      if (identical(error, writeFailure)) {
        Error.throwWithStackTrace(
          VisitRecordNotCommittedException(error),
          stack,
        );
      }
      rethrow;
    }
    return record;
  }

  @override
  Future<PilgrimageVisitRecord> updateVisitRecordColorGrading({
    required String planId,
    required String recordId,
    required String originalPhotoPath,
    required String gradedPhotoPath,
    required String colorGradingMode,
    required String colorGradingParamsJson,
    required double colorGradingIntensity,
  }) async {
    Object? writeFailure;
    try {
      await _database.transaction(() async {
        try {
          final updated =
              await (_database.update(_database.visitRecords)..where(
                    (table) =>
                        table.planId.equals(planId) & table.id.equals(recordId),
                  ))
                  .write(
                    VisitRecordsCompanion(
                      originalPhotoPath: Value(originalPhotoPath),
                      gradedPhotoPath: Value(gradedPhotoPath),
                      colorGradingMode: Value(colorGradingMode),
                      colorGradingParamsJson: Value(colorGradingParamsJson),
                      colorGradingIntensity: Value(colorGradingIntensity),
                    ),
                  );
          if (updated == 0) {
            throw StateError('Visit record $recordId does not exist.');
          }
          await _touchPlan(planId);
        } catch (error) {
          writeFailure = error;
          rethrow;
        }
      }, requireNew: true);
    } catch (error, stack) {
      // As in createVisitRecord: only an action error rethrown after a
      // successful rollback proves the new graded photo was not stored.
      if (identical(error, writeFailure)) {
        Error.throwWithStackTrace(
          VisitRecordNotCommittedException(error),
          stack,
        );
      }
      rethrow;
    }
    return _visitRecordFromRow(await _visitRecordRowById(planId, recordId));
  }

  @override
  Future<PilgrimageVisitRecord> clearVisitRecordColorGrading({
    required String planId,
    required String recordId,
  }) async {
    await (_database.update(_database.visitRecords)..where(
          (table) => table.planId.equals(planId) & table.id.equals(recordId),
        ))
        .write(
          const VisitRecordsCompanion(
            originalPhotoPath: Value(null),
            gradedPhotoPath: Value(null),
            colorGradingMode: Value(null),
            colorGradingParamsJson: Value(null),
            colorGradingIntensity: Value(null),
          ),
        );
    await _touchPlan(planId);
    return _visitRecordFromRow(await _visitRecordRowById(planId, recordId));
  }

  @override
  Future<void> deleteVisitRecord({
    required String planId,
    required String recordId,
  }) async {
    await (_database.delete(_database.visitRecords)..where(
          (table) => table.planId.equals(planId) & table.id.equals(recordId),
        ))
        .go();
    await _touchPlan(planId);
  }

  @override
  Future<void> deletePlan(String id) async {
    await _database.transaction(() async {
      final count = await _database.plans.count().getSingle();
      if (count <= 1) {
        throw StateError('At least one plan is required.');
      }

      await (_database.delete(
        _database.visitRecords,
      )..where((table) => table.planId.equals(id))).go();
      await (_database.delete(
        _database.points,
      )..where((table) => table.planId.equals(id))).go();
      await (_database.delete(
        _database.planGroups,
      )..where((table) => table.planId.equals(id))).go();
      await (_database.delete(
        _database.works,
      )..where((table) => table.planId.equals(id))).go();
      await (_database.delete(
        _database.plans,
      )..where((table) => table.id.equals(id))).go();

      final activeExists =
          await (_database.select(_database.plans)
                ..where((table) => table.active.equals(true))
                ..limit(1))
              .getSingleOrNull();
      if (activeExists == null) {
        final nextPlan =
            await (_database.select(_database.plans)
                  ..orderBy([
                    (table) => OrderingTerm.asc(table.orderIndex),
                    (table) => OrderingTerm.asc(table.createdAt),
                    (table) => OrderingTerm.asc(table.id),
                  ])
                  ..limit(1))
                .getSingle();
        await (_database.update(_database.plans)
              ..where((table) => table.id.equals(nextPlan.id)))
            .write(const PlansCompanion(active: Value(true)));
      }
    });
  }

  @override
  Future<void> saveAppSettings(AppSettings settings) async {
    final existing = await (_database.select(
      _database.appSettingsEntries,
    )..where((row) => row.id.equals('default'))).getSingleOrNull();
    await _database
        .into(_database.appSettingsEntries)
        .insertOnConflictUpdate(
          AppSettingsEntriesCompanion.insert(
            id: 'default',
            uiScale: Value(settings.uiScale.clamp(0.8, 1.0)),
            fontScale: Value(settings.fontScale.clamp(0.7, 1.4)),
            themeMode: Value(settings.themeMode.name),
            cameraAspectRatio: Value(settings.cameraFallbackAspectRatio.name),
            cameraCaptureAspectRatio: Value(
              settings.cameraCaptureAspectRatio.name,
            ),
            cameraMinZoom: Value(settings.cameraMinZoom.clamp(0.1, 20.0)),
            cameraMaxZoom: Value(settings.cameraMaxZoom.clamp(1.0, 20.0)),
            cameraGridEnabled: Value(settings.cameraGridEnabled),
            cameraDiagonalsEnabled: Value(settings.cameraDiagonalsEnabled),
            mapShowPlanRoute: Value(settings.mapShowPlanRoute),
            referenceImageScale: Value(
              settings.referenceImageScale.clamp(0.8, 1.0),
            ),
            photoLocationStrategy: Value(settings.photoLocationStrategy.name),
            nearestAssignDistanceMeters: Value(
              settings.nearestAssignDistanceMeters.clamp(50.0, 5000.0),
            ),
            themePalette: Value(settings.themePalette.name),
            mapTileProvider: Value(settings.mapTileProvider.name),
            openFreeMapStyle: Value(settings.openFreeMapStyle.name),
            anitabiImageSource: Value(settings.anitabiImageSource.name),
            anitabiSiteBaseUrl: Value(settings.anitabiSiteBaseUrl.trim()),
            anitabiStaticDataBaseUrl: Value(
              settings.anitabiStaticDataBaseUrl.trim(),
            ),
            anitabiApiBaseUrl: Value(settings.anitabiApiBaseUrl.trim()),
            anitabiOfficialImageBaseUrl: Value(
              settings.anitabiOfficialImageBaseUrl.trim(),
            ),
            anitabiMirrorImageBaseUrl: Value(
              settings.anitabiMirrorImageBaseUrl.trim(),
            ),
            navigationApp: Value(settings.navigationApp.name),
            valhallaBaseUrl: Value(
              normalizeValhallaBaseUrl(settings.valhallaBaseUrl),
            ),
            customXyzTileUrl: Value(settings.customXyzTileUrl.trim()),
            customMapLibreStyleUrl: Value(
              settings.customMapLibreStyleUrl.trim(),
            ),
            saveVisitPhotoToGallery: Value(settings.saveVisitPhotoToGallery),
            autoSaveComparisonToGallery: Value(
              settings.autoSaveComparisonToGallery,
            ),
            comparisonShowPilgrimName: Value(
              settings.comparisonShowPilgrimName,
            ),
            comparisonPilgrimName: Value(settings.comparisonPilgrimName.trim()),
            comparisonExportConfigJson: Value(
              settings.comparisonExportConfigJson.trim(),
            ),
            anitabiRemoteStateJson: Value(settings.anitabiRemoteStateJson),
            routePlannerSkillTipShown: Value(
              settings.routePlannerSkillTipShown,
            ),
            routePlannerSkillPromotionDismissed: Value(
              settings.routePlannerSkillPromotionDismissed ||
                  (existing?.routePlannerSkillPromotionDismissed ?? false),
            ),
            hideImportedPointsOnImportMap: Value(
              settings.hideImportedPointsOnImportMap,
            ),
            mapShowThumbnailMarkers: Value(settings.mapShowThumbnailMarkers),
            mapShowGroupAreas: Value(settings.mapShowGroupAreas),
            importMapShowThumbnailMarkers: Value(
              settings.importMapShowThumbnailMarkers,
            ),
            importMapShowGroupAreas: Value(settings.importMapShowGroupAreas),
            recordCompareMode: Value(settings.recordCompareMode.name),
            comparisonExportConfigMigrated: Value(
              settings.comparisonExportConfigMigrated,
            ),
            customThemeColorName: Value(settings.customThemeColorName.trim()),
            customThemeColorValue: Value(settings.customThemeColorValue),
            customThemeColorsJson: Value(
              jsonEncode(
                settings.customThemeColors
                    .map((color) => color.toJson())
                    .toList(growable: false),
              ),
            ),
            customCameraAspectRatioWidth: Value(
              settings.customCameraAspectRatioWidth.clamp(0.1, 99.0),
            ),
            customCameraAspectRatioHeight: Value(
              settings.customCameraAspectRatioHeight.clamp(0.1, 99.0),
            ),
            mapThumbnailVisibleThreshold: Value(
              settings.mapThumbnailVisibleThreshold.clamp(0, 200),
            ),
            mapThumbnailConcurrentLoads: Value(
              settings.mapThumbnailConcurrentLoads.clamp(1, 30),
            ),
            showPlanGroupProgress: Value(settings.showPlanGroupProgress),
            dismissPlanActionsOnOutsideTap: Value(
              settings.dismissPlanActionsOnOutsideTap,
            ),
            hideCompletedPointsOnMap: Value(settings.hideCompletedPointsOnMap),
            mapMarkerClusteringEnabled: Value(
              settings.mapMarkerClusteringEnabled,
            ),
            mapMarkerClusterRadius: Value(
              settings.mapMarkerClusterRadius.clamp(32, 120),
            ),
            mapMarkerClusterMaxZoom: Value(
              settings.mapMarkerClusterMaxZoom.clamp(10, 22),
            ),
            mapGroupAreaRadiusMeters: Value(
              settings.mapGroupAreaRadiusMeters.clamp(25, 500),
            ),
            mapMarkerScale: Value(settings.mapMarkerScale.clamp(0.6, 1.2)),
            mapMaxZoom: Value(settings.mapMaxZoom.clamp(16, 24)),
            mapAppearance: Value(settings.mapAppearance.name),
            continuousMapLocation: Value(settings.continuousMapLocation),
          ),
        );
  }

  PilgrimageVisitRecord _visitRecordFromRow(VisitRecord row) {
    return PilgrimageVisitRecord(
      id: row.id,
      planId: row.planId,
      pointId: row.pointId,
      workId: row.workId,
      workTitle: row.workTitle,
      workSubtitle: row.workSubtitle,
      pointName: row.pointName,
      pointSubtitle: row.pointSubtitle,
      photoPath: row.photoPath,
      originalPhotoPath: row.originalPhotoPath,
      gradedPhotoPath: row.gradedPhotoPath,
      colorGradingMode: row.colorGradingMode,
      colorGradingParamsJson: row.colorGradingParamsJson,
      colorGradingIntensity: row.colorGradingIntensity,
      referenceImagePath: row.referenceImagePath,
      referenceImageUrl: _canonicalReferenceUrl(row.referenceImageUrl),
      referenceMode: row.referenceMode,
      capturedAt: row.capturedAt,
    );
  }

  Future<void> _repairManagedFilePathsIfNeeded() {
    final existing = _managedPathRepair;
    if (existing != null) {
      return existing;
    }
    // Path repair is best-effort housekeeping: a failure must not stop plans
    // from loading. It is cleared so a later load can try again.
    late final Future<void> repair;
    repair = (managedPathRepairForTesting ?? _repairManagedFilePaths)()
        .catchError((Object error) {
          debugPrint('Managed file path repair failed: $error');
          if (identical(_managedPathRepair, repair)) {
            _managedPathRepair = null;
          }
        });
    _managedPathRepair = repair;
    return repair;
  }

  Future<void> _repairManagedFilePaths() async {
    final pointRows = await _database.select(_database.points).get();
    final pointCandidates = pointRows
        .where(_pointNeedsManagedPathRepair)
        .toList(growable: false);
    for (final row in pointCandidates) {
      final thumbnailPath = await _rebasedPathOrNull(
        row.referenceThumbnailPath,
      );
      final fullImagePath = await _rebasedPathOrNull(
        row.referenceFullImagePath,
      );
      if (thumbnailPath == null && fullImagePath == null) {
        continue;
      }
      await (_database.update(
        _database.points,
      )..where((table) => table.id.equals(row.id))).write(
        PointsCompanion(
          referenceThumbnailPath: thumbnailPath == null
              ? const Value.absent()
              : Value(thumbnailPath),
          referenceFullImagePath: fullImagePath == null
              ? const Value.absent()
              : Value(fullImagePath),
        ),
      );
    }

    final rows = await _database.select(_database.visitRecords).get();
    final candidates = rows
        .where(_visitRecordNeedsManagedPathRepair)
        .toList(growable: false);
    if (candidates.isEmpty) {
      return;
    }

    for (final row in candidates) {
      final photoPath = await _rebasedPathOrNull(row.photoPath);
      final originalPhotoPath = await _rebasedPathOrNull(row.originalPhotoPath);
      final gradedPhotoPath = await _rebasedPathOrNull(row.gradedPhotoPath);
      final referenceImagePath = await _rebasedPathOrNull(
        row.referenceImagePath,
      );

      if (photoPath == null &&
          originalPhotoPath == null &&
          gradedPhotoPath == null &&
          referenceImagePath == null) {
        continue;
      }

      await (_database.update(
        _database.visitRecords,
      )..where((table) => table.id.equals(row.id))).write(
        VisitRecordsCompanion(
          photoPath: photoPath == null
              ? const Value.absent()
              : Value(photoPath),
          originalPhotoPath: originalPhotoPath == null
              ? const Value.absent()
              : Value(originalPhotoPath),
          gradedPhotoPath: gradedPhotoPath == null
              ? const Value.absent()
              : Value(gradedPhotoPath),
          referenceImagePath: referenceImagePath == null
              ? const Value.absent()
              : Value(referenceImagePath),
        ),
      );
    }
  }

  bool _pointNeedsManagedPathRepair(Point row) {
    return hasPotentiallyRebasableAppManagedFilePath(
          row.referenceThumbnailPath,
        ) ||
        hasPotentiallyRebasableAppManagedFilePath(row.referenceFullImagePath);
  }

  bool _visitRecordNeedsManagedPathRepair(VisitRecord row) {
    return hasPotentiallyRebasableAppManagedFilePath(row.photoPath) ||
        hasPotentiallyRebasableAppManagedFilePath(row.originalPhotoPath) ||
        hasPotentiallyRebasableAppManagedFilePath(row.gradedPhotoPath) ||
        hasPotentiallyRebasableAppManagedFilePath(row.referenceImagePath);
  }

  Future<String?> _rebasedPathOrNull(String? path) async {
    if (!hasPotentiallyRebasableAppManagedFilePath(path)) {
      return null;
    }
    final resolution = await resolveAppManagedFilePath(path);
    if (!resolution.exists || !resolution.rebased) {
      return null;
    }
    return resolution.resolvedPath;
  }

  @override
  Future<PilgrimagePlan> deletePointFromPlan({
    required String planId,
    required String pointId,
  }) async {
    return deletePointsFromPlan(planId: planId, pointIds: {pointId});
  }

  @override
  Future<PilgrimagePlan> deletePointsFromPlan({
    required String planId,
    required Set<String> pointIds,
  }) async {
    if (pointIds.isEmpty) {
      return _planFromRow(await _planRowById(planId));
    }

    final storagePointIds = _storageIds(planId, pointIds);
    await _database.transaction(() async {
      final previousCurrentPoint = await _currentPointModel(planId);
      final deletedCurrentPoint =
          await (_database.select(_database.points)
                ..where(
                  (table) =>
                      table.planId.equals(planId) &
                      table.id.isIn(storagePointIds) &
                      table.isCurrent.equals(true),
                )
                ..limit(1))
              .getSingleOrNull() !=
          null;

      await (_database.delete(_database.points)..where(
            (table) =>
                table.planId.equals(planId) & table.id.isIn(storagePointIds),
          ))
          .go();

      if (deletedCurrentPoint) {
        await _setFirstPendingPointCurrent(planId, after: previousCurrentPoint);
      }

      await _touchPlan(planId);
    });

    return _planFromRow(await _planRowById(planId));
  }

  @override
  Future<PilgrimagePlan> reorderPoints({
    required String planId,
    required List<String> pointIds,
  }) async {
    await _database.transaction(() async {
      for (var index = 0; index < pointIds.length; index += 1) {
        final storagePointId = _storageId(planId, pointIds[index]);
        await (_database.update(_database.points)..where(
              (table) =>
                  table.planId.equals(planId) & table.id.equals(storagePointId),
            ))
            .write(PointsCompanion(sortOrder: Value(index)));
      }

      await _touchPlan(planId);
    });

    return _planFromRow(await _planRowById(planId));
  }

  @override
  Future<PilgrimagePlan> reorderGroupPoints({
    required String planId,
    required String groupId,
    required List<String> pointIds,
  }) async {
    await _database.transaction(() async {
      for (var index = 0; index < pointIds.length; index += 1) {
        final storagePointId = _storageId(planId, pointIds[index]);
        await (_database.update(_database.points)..where(
              (table) =>
                  table.planId.equals(planId) &
                  table.groupId.equals(groupId) &
                  table.id.equals(storagePointId),
            ))
            .write(PointsCompanion(groupOrderIndex: Value(index)));
      }

      await _touchPlan(planId);
    });

    return _planFromRow(await _planRowById(planId));
  }

  Future<void> _seedIfNeeded() async {
    final count = await _database.plans.count().getSingle();
    if (count > 0) {
      return;
    }

    await _database.transaction(() async {
      await _insertPlan(samplePilgrimagePlan, active: true);
    });
  }

  Future<void> _insertPlan(PilgrimagePlan plan, {required bool active}) async {
    final orderIndex = await _nextPlanOrderIndex();
    await _database
        .into(_database.plans)
        .insert(
          PlansCompanion.insert(
            id: plan.id,
            name: plan.name,
            area: plan.area,
            memo: Value(plan.memo),
            currentGroupId: Value(plan.currentGroupId),
            active: Value(active),
            orderIndex: Value(orderIndex),
            createdAt: plan.createdAt,
            updatedAt: plan.updatedAt,
          ),
        );

    for (final group in plan.groups) {
      await _insertPilgrimagePlanGroup(planId: plan.id, group: group);
    }

    for (final work in plan.works) {
      await _upsertWork(planId: plan.id, work: work);
    }

    for (var index = 0; index < plan.points.length; index += 1) {
      final point = plan.points[index];
      await _upsertWork(planId: plan.id, work: point.work);
      await _database
          .into(_database.points)
          .insert(
            _pointCompanion(
              planId: plan.id,
              point: point,
              sortOrder: index,
              isCurrent: point.hasCoordinate && plan.currentPointId == point.id,
              completedAt: plan.completedPointIds.contains(point.id)
                  ? plan.updatedAt
                  : null,
            ),
          );
    }

    if (plan.points.isNotEmpty && plan.currentPointId == null) {
      await _setFirstPendingPointCurrent(plan.id);
    }
  }

  Future<int> _nextPlanOrderIndex() async {
    final result = await _database
        .customSelect(
          'SELECT COALESCE(MAX(order_index), -1) + 1 AS next_order_index '
          'FROM plans',
          readsFrom: {_database.plans},
        )
        .getSingle();
    return result.read<int>('next_order_index');
  }

  /// Inserts [work], or only fills columns missing from the stored row: an
  /// embedded (possibly stale) work copy on a point must never overwrite or
  /// clear the plan's shared work. Same rule as the sample repository.
  Future<void> _upsertWork({
    required String planId,
    required PilgrimageWork work,
  }) async {
    final storageId = _storageId(planId, work.id);
    final existing = await (_database.select(
      _database.works,
    )..where((table) => table.id.equals(storageId))).getSingleOrNull();
    if (existing == null) {
      await _database
          .into(_database.works)
          .insert(
            WorksCompanion.insert(
              id: storageId,
              planId: planId,
              bangumiId: Value(work.bangumiId),
              bangumiSubjectType: Value(work.bangumiSubjectType?.name),
              coverImageUrl: Value(work.coverImageUrl),
              title: work.title,
              subtitle: work.subtitle,
              city: work.city,
              source: work.source.name,
            ),
          );
      return;
    }

    await _fillStoredWork(planId: planId, existing: existing, work: work);
  }

  Future<PilgrimageWork> _fillStoredWork({
    required String planId,
    required Work existing,
    required PilgrimageWork work,
  }) async {
    final storageId = existing.id;
    final stored = _workFromRow(existing, planId);
    final merged = fillMissingWorkFields(stored, work);
    Value<T> changed<T>(T storedValue, T mergedValue) =>
        storedValue == mergedValue ? const Value.absent() : Value(mergedValue);
    final update = WorksCompanion(
      bangumiId: changed(stored.bangumiId, merged.bangumiId),
      bangumiSubjectType: stored.bangumiSubjectType == merged.bangumiSubjectType
          ? const Value.absent()
          : Value(merged.bangumiSubjectType?.name),
      coverImageUrl: changed(stored.coverImageUrl, merged.coverImageUrl),
      title: changed(stored.title, merged.title),
      subtitle: changed(stored.subtitle, merged.subtitle),
      city: changed(stored.city, merged.city),
    );
    if (update.bangumiId.present ||
        update.bangumiSubjectType.present ||
        update.coverImageUrl.present ||
        update.title.present ||
        update.subtitle.present ||
        update.city.present) {
      await (_database.update(
        _database.works,
      )..where((table) => table.id.equals(storageId))).write(update);
    }
    return merged;
  }

  Future<void> _insertPilgrimagePlanGroup({
    required String planId,
    required PilgrimagePlanGroup group,
  }) async {
    await _database
        .into(_database.planGroups)
        .insert(
          PlanGroupsCompanion.insert(
            id: group.id,
            planId: planId,
            name: group.name,
            orderIndex: Value(group.orderIndex),
            orderMode: Value(group.orderMode.name),
            anchorName: Value(group.anchorName),
            anchorLatitude: Value(group.anchorLatitude),
            anchorLongitude: Value(group.anchorLongitude),
            anchorPointId: Value(
              group.anchorPointId == null
                  ? null
                  : _storageId(planId, group.anchorPointId!),
            ),
            note: Value(group.note),
            createdAt: group.createdAt,
          ),
        );
  }

  PointsCompanion _pointCompanion({
    required String planId,
    required PilgrimagePoint point,
    required int sortOrder,
    bool isCurrent = false,
    DateTime? completedAt,
  }) {
    return PointsCompanion.insert(
      id: _storageId(planId, point.id),
      planId: planId,
      workId: _storageId(planId, point.work.id),
      name: point.name,
      subtitle: point.subtitle,
      latitude: point.position.latitude,
      longitude: point.position.longitude,
      episodeLabel: point.episodeLabel,
      referenceLabel: point.referenceLabel,
      source: point.source.name,
      sourceId: Value(point.sourceId),
      referenceImageUrl: Value(_canonicalReferenceUrl(point.referenceImageUrl)),
      referenceThumbnailPath: Value(point.referenceThumbnailPath),
      referenceFullImagePath: Value(point.referenceFullImagePath),
      sourceUrl: Value(point.sourceUrl),
      note: Value(point.note),
      groupId: Value(point.groupId),
      groupOrderIndex: Value(point.groupOrderIndex),
      sortOrder: Value(sortOrder),
      isCurrent: Value(isCurrent),
      completedAt: Value(completedAt),
    );
  }

  String _uniquePlanName(String baseName, Set<String> existingNames) {
    final trimmed = baseName.trim().isEmpty ? '导入的巡礼计划' : baseName.trim();
    if (!existingNames.contains(trimmed)) {
      return trimmed;
    }

    var index = 2;
    while (existingNames.contains('$trimmed ($index)')) {
      index += 1;
    }
    return '$trimmed ($index)';
  }

  String _importedRecordId(String recordId, DateTime now) {
    return 'imported-${now.microsecondsSinceEpoch}-$recordId';
  }

  List<PilgrimageWork> _remapWorks(
    List<PilgrimageWork> works,
    Map<String, String> workIdMap,
  ) {
    return [
      for (final work in works)
        PilgrimageWork(
          id: workIdMap[work.id] ?? work.id,
          bangumiId: work.bangumiId,
          bangumiSubjectType: work.bangumiSubjectType,
          coverImageUrl: work.coverImageUrl,
          title: work.title,
          subtitle: work.subtitle,
          city: work.city,
          source: work.source,
        ),
    ];
  }

  List<PilgrimagePlanGroup> _remapGroups(
    List<PilgrimagePlanGroup> groups,
    Map<String, String> groupIdMap,
    Map<String, String> pointIdMap,
  ) {
    return [
      for (final group in groups)
        PilgrimagePlanGroup(
          id: groupIdMap[group.id] ?? group.id,
          name: group.name,
          orderIndex: group.orderIndex,
          orderMode: group.orderMode,
          anchorName: group.anchorName,
          anchorLatitude: group.anchorLatitude,
          anchorLongitude: group.anchorLongitude,
          anchorPointId: group.anchorPointId == null
              ? null
              : pointIdMap[group.anchorPointId] ?? group.anchorPointId,
          note: group.note,
          createdAt: group.createdAt,
        ),
    ];
  }

  List<PilgrimagePoint> _remapPoints(
    List<PilgrimagePoint> points,
    Map<String, String> workIdMap,
    Map<String, String> pointIdMap,
    Map<String, String> groupIdMap,
  ) {
    return [
      for (final point in points)
        PilgrimagePoint(
          id: pointIdMap[point.id] ?? point.id,
          work: PilgrimageWork(
            id: workIdMap[point.work.id] ?? point.work.id,
            bangumiId: point.work.bangumiId,
            bangumiSubjectType: point.work.bangumiSubjectType,
            coverImageUrl: point.work.coverImageUrl,
            title: point.work.title,
            subtitle: point.work.subtitle,
            city: point.work.city,
            source: point.work.source,
          ),
          name: point.name,
          subtitle: point.subtitle,
          position: point.position,
          episodeLabel: point.episodeLabel,
          referenceLabel: point.referenceLabel,
          source: point.source,
          sourceId: point.sourceId,
          referenceImageUrl: _canonicalReferenceUrl(point.referenceImageUrl),
          referenceThumbnailPath: point.referenceThumbnailPath,
          referenceFullImagePath: point.referenceFullImagePath,
          sourceUrl: point.sourceUrl,
          note: point.note,
          groupId: point.groupId == null
              ? null
              : groupIdMap[point.groupId] ?? point.groupId,
          groupOrderIndex: point.groupOrderIndex,
        ),
    ];
  }

  Future<PilgrimagePlan> _planFromRow(Plan row) async {
    final works = await (_database.select(
      _database.works,
    )..where((table) => table.planId.equals(row.id))).get();
    final workById = {
      for (final work in works) work.id: _workFromRow(work, row.id),
    };
    final groups =
        await (_database.select(_database.planGroups)
              ..where((table) => table.planId.equals(row.id))
              ..orderBy([(table) => OrderingTerm.asc(table.orderIndex)]))
            .get();
    final points =
        await (_database.select(_database.points)
              ..where((table) => table.planId.equals(row.id))
              ..orderBy([(table) => OrderingTerm.asc(table.sortOrder)]))
            .get();

    final completedPointIds = {
      for (final point in points)
        if (point.completedAt != null) _modelId(row.id, point.id),
    };
    final currentPointId = points
        .where(
          (point) =>
              point.isCurrent &&
              point.completedAt == null &&
              !PilgrimagePoint.isPendingPosition(
                LatLng(point.latitude, point.longitude),
              ),
        )
        .firstOrNull
        ?.id;

    return PilgrimagePlan(
      id: row.id,
      name: row.name,
      area: row.area,
      memo: row.memo,
      works: workById.values.toList(growable: false),
      groups: groups
          .map((group) => _groupFromRow(group, row.id))
          .toList(growable: false),
      points: points
          .map((point) => _pointFromRow(point, workById[point.workId], row.id))
          .toList(growable: false),
      createdAt: row.createdAt,
      updatedAt: row.updatedAt,
      currentPointId: currentPointId == null
          ? null
          : _modelId(row.id, currentPointId),
      currentGroupId: row.currentGroupId,
      completedPointIds: completedPointIds,
    );
  }

  Future<PilgrimagePlan> _loadPlanWithCurrentTargetRepair(Plan row) async {
    var plan = await _planFromRow(row);
    if (plan.currentPointId != null || plan.points.isEmpty) {
      return plan;
    }

    final hasPendingPoint = plan.points.any(
      (point) =>
          point.hasCoordinate && !plan.completedPointIds.contains(point.id),
    );
    if (!hasPendingPoint) {
      return plan;
    }

    await _setFirstPendingPointCurrent(plan.id);
    plan = await _planFromRow(await _planRowById(plan.id));
    return plan;
  }

  PilgrimageWork _workFromRow(Work row, String planId) {
    return PilgrimageWork(
      id: _modelId(planId, row.id),
      bangumiId: row.bangumiId,
      bangumiSubjectType: _bangumiSubjectTypeFromName(row.bangumiSubjectType),
      coverImageUrl: row.coverImageUrl,
      title: row.title,
      subtitle: row.subtitle,
      city: row.city,
      source: _workSourceFromName(row.source),
    );
  }

  PilgrimagePlanGroup _groupFromRow(PlanGroup row, String planId) {
    return PilgrimagePlanGroup(
      id: row.id,
      name: row.name,
      orderIndex: row.orderIndex,
      orderMode: _groupOrderModeFromName(row.orderMode),
      anchorName: row.anchorName,
      anchorLatitude: row.anchorLatitude,
      anchorLongitude: row.anchorLongitude,
      anchorPointId: row.anchorPointId == null
          ? null
          : _modelId(planId, row.anchorPointId!),
      note: row.note,
      createdAt: row.createdAt,
    );
  }

  PilgrimagePoint _pointFromRow(
    Point row,
    PilgrimageWork? work,
    String planId,
  ) {
    final resolvedWork =
        work ??
        PilgrimageWork(
          id: _modelId(planId, row.workId),
          title: '未知作品',
          subtitle: 'Unknown Work',
          city: '未设置地区',
          source: WorkSource.manual,
        );

    return PilgrimagePoint(
      id: _modelId(planId, row.id),
      work: resolvedWork,
      name: row.name,
      subtitle: row.subtitle,
      position: LatLng(row.latitude, row.longitude),
      episodeLabel: row.episodeLabel,
      referenceLabel: row.referenceLabel,
      source: _pointSourceFromName(row.source),
      sourceId: row.sourceId,
      referenceImageUrl: _canonicalReferenceUrl(row.referenceImageUrl),
      referenceThumbnailPath: row.referenceThumbnailPath,
      referenceFullImagePath: row.referenceFullImagePath,
      sourceUrl: row.sourceUrl,
      note: row.note,
      groupId: row.groupId,
      groupOrderIndex: row.groupOrderIndex,
    );
  }

  WorkSource _workSourceFromName(String name) {
    return WorkSource.values.firstWhere(
      (source) => source.name == name,
      orElse: () => WorkSource.manual,
    );
  }

  BangumiSubjectType? _bangumiSubjectTypeFromName(String? name) {
    if (name == null) {
      return null;
    }
    for (final type in BangumiSubjectType.values) {
      if (type.name == name) {
        return type;
      }
    }
    return null;
  }

  PointSource _pointSourceFromName(String name) {
    return PointSource.values.firstWhere(
      (source) => source.name == name,
      orElse: () => PointSource.manual,
    );
  }

  PlanGroupOrderMode _groupOrderModeFromName(String name) {
    return PlanGroupOrderMode.values.firstWhere(
      (mode) => mode.name == name,
      orElse: () => PlanGroupOrderMode.unordered,
    );
  }

  CameraPhotoAspectRatio _cameraAspectRatioFromName(String name) {
    return CameraPhotoAspectRatio.values.firstWhere(
      (ratio) => ratio.name == name,
      orElse: () => CameraPhotoAspectRatio.auto,
    );
  }

  CameraPhotoAspectRatio _fallbackCameraAspectRatioFromName(String name) {
    final ratio = _cameraAspectRatioFromName(name);
    return ratio == CameraPhotoAspectRatio.auto ||
            ratio == CameraPhotoAspectRatio.landscape16x9
        ? CameraPhotoAspectRatio.native
        : ratio;
  }

  PhotoLocationStrategy _photoLocationStrategyFromName(String name) {
    return PhotoLocationStrategy.values.firstWhere(
      (strategy) => strategy.name == name,
      orElse: () => PhotoLocationStrategy.askOnFirstCapture,
    );
  }

  AppThemePalette _themePaletteFromName(String name) {
    return AppThemePalette.values.firstWhere(
      (palette) => palette.name == name,
      orElse: () => AppThemePalette.classicGreen,
    );
  }

  AppThemeMode _themeModeFromName(String name) {
    return AppThemeMode.values.firstWhere(
      (mode) => mode.name == name,
      orElse: () => AppThemeMode.light,
    );
  }

  List<CustomThemeColor> _customThemeColorsFromJson(String source) {
    try {
      final decoded = jsonDecode(source);
      if (decoded is! List) {
        return const [];
      }
      return decoded
          .map(CustomThemeColor.fromJson)
          .whereType<CustomThemeColor>()
          .toList(growable: false);
    } catch (_) {
      return const [];
    }
  }

  MapTileProvider _mapTileProviderFromName(String name) {
    return MapTileProvider.values.firstWhere(
      (provider) => provider.name == name,
      orElse: () => MapTileProvider.openFreeMap,
    );
  }

  OpenFreeMapStyle _openFreeMapStyleFromName(String name) {
    return OpenFreeMapStyle.values.firstWhere(
      (style) => style.name == name,
      orElse: () => OpenFreeMapStyle.liberty,
    );
  }

  AnitabiImageSource _anitabiImageSourceFromName(String name) {
    return AnitabiImageSource.values.firstWhere(
      (source) => source.name == name,
      orElse: () => AnitabiImageSource.auto,
    );
  }

  NavigationApp _navigationAppFromName(String name) {
    return NavigationApp.values.firstWhere(
      (app) => app.name == name,
      orElse: () => NavigationApp.googleMaps,
    );
  }

  static const _storageIdSeparator = '::';

  String _storageId(String planId, String modelId) {
    final prefix = '$planId$_storageIdSeparator';
    if (modelId.startsWith(prefix)) {
      return modelId;
    }
    return '$prefix$modelId';
  }

  List<String> _storageIds(String planId, Iterable<String> modelIds) {
    return modelIds
        .map((modelId) => _storageId(planId, modelId))
        .toList(growable: false);
  }

  String _modelId(String planId, String storageId) {
    final prefix = '$planId$_storageIdSeparator';
    if (storageId.startsWith(prefix)) {
      return storageId.substring(prefix.length);
    }
    return storageId;
  }

  Future<Plan> _planRowById(String planId) {
    return (_database.select(
      _database.plans,
    )..where((table) => table.id.equals(planId))).getSingle();
  }

  Future<VisitRecord> _visitRecordRowById(String planId, String recordId) {
    return (_database.select(_database.visitRecords)..where(
          (table) => table.planId.equals(planId) & table.id.equals(recordId),
        ))
        .getSingle();
  }

  Future<void> _touchPlan(String planId) {
    return (_database.update(_database.plans)
          ..where((table) => table.id.equals(planId)))
        .write(PlansCompanion(updatedAt: Value(DateTime.now())));
  }

  Future<void> _clearCurrentPoint(String planId) {
    return (_database.update(_database.points)
          ..where((table) => table.planId.equals(planId)))
        .write(const PointsCompanion(isCurrent: Value(false)));
  }

  Future<bool> _hasCurrentPoint(String planId) async {
    final currentPoint =
        await (_database.select(_database.points)
              ..where(
                (table) =>
                    table.planId.equals(planId) &
                    table.isCurrent.equals(true) &
                    table.completedAt.isNull() &
                    (table.latitude.equals(-90) & table.longitude.equals(0))
                        .not(),
              )
              ..limit(1))
            .getSingleOrNull();
    return currentPoint != null;
  }

  /// The plan's current point as a model, read before a bulk change removes
  /// or completes it so the next target can continue from its group.
  Future<PilgrimagePoint?> _currentPointModel(String planId) async {
    final plan = await _planFromRow(await _planRowById(planId));
    return plan.points
        .where((point) => point.id == plan.currentPointId)
        .firstOrNull;
  }

  /// Picks the next target with the same group walk as the UI and the sample
  /// repository: continue after [after]'s group when given, otherwise start
  /// with the first group; ungrouped points come last.
  Future<void> _setFirstPendingPointCurrent(
    String planId, {
    PilgrimagePoint? after,
  }) async {
    await _clearCurrentPoint(planId);
    final plan = await _planFromRow(await _planRowById(planId));
    final nextPoint = after == null
        ? firstPendingPointInPlanOrder(
            points: plan.points,
            groups: plan.groups,
            completedPointIds: plan.completedPointIds,
          )
        : nextPendingPointAfterCompletion(
            points: plan.points,
            groups: plan.groups,
            completedPoint: after,
            completedPointIds: plan.completedPointIds,
          );

    if (nextPoint == null) {
      return;
    }

    final storagePointId = _storageId(planId, nextPoint.id);
    await (_database.update(_database.points)..where(
          (table) =>
              table.planId.equals(planId) & table.id.equals(storagePointId),
        ))
        .write(const PointsCompanion(isCurrent: Value(true)));
  }
}

String? _canonicalReferenceUrl(String? url) {
  final normalized = canonicalAnitabiImageUrl(url);
  if (normalized == null || normalized.trim().isEmpty) {
    return null;
  }
  return normalized;
}
