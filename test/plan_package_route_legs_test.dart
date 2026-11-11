import 'dart:convert';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:miriago/data/sample_pilgrimage_repository.dart';
import 'package:miriago/map/route_leg_cache.dart';
import 'package:miriago/map/valhalla_route_client.dart';
import 'package:miriago/plan/plan_group_utils.dart';
import 'package:miriago/plan_transfer/plan_export_v2.dart';
import 'package:miriago/plan_transfer/plan_import_package.dart';

class _MemoryStore implements RouteLegStore {
  String? contents;

  @override
  bool get isSupported => true;

  @override
  Future<String?> read() async => contents;

  @override
  Future<void> write(String value) async => contents = value;

  @override
  Future<void> delete() async => contents = null;

  @override
  Future<int> byteCount() async => contents?.length ?? 0;
}

CachedRouteLeg _leg(LatLng from, LatLng to) => CachedRouteLeg(
  from: from,
  to: to,
  shape: [from, LatLng(from.latitude, to.longitude), to],
  maneuvers: const [
    NavigationManeuver(
      type: 10,
      instruction: '右转',
      distanceKm: 0.3,
      beginShapeIndex: 0,
      endShapeIndex: 2,
    ),
  ],
  distanceKm: 0.3,
  duration: const Duration(minutes: 4),
  cachedAt: DateTime.utc(2026, 3, 1),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a package carries the plan\'s cached legs, and only those', () async {
    final plan = await SamplePilgrimageRepository().loadActivePlan();
    final groups = planGroupBuckets(plan, const {});
    final pairs = [
      for (var index = 0; index < groups.length; index += 1)
        ...routeLegPairs(routeStopsForGroup(groups, index)),
    ];
    expect(pairs, isNotEmpty);

    final cache = RouteLegCache(storeOverride: _MemoryStore());
    await cache.ensureLoaded();
    final unrelated = _leg(const LatLng(10, 10), const LatLng(10.001, 10));
    await cache.putAll([
      for (final (from, to) in pairs.take(2)) _leg(from, to),
      unrelated,
    ]);
    final legs = planRouteLegs(plan, cache);
    expect(legs, hasLength(pairs.take(2).length));

    final exported = await buildPlanExportV2Package(
      plan: plan,
      visitRecords: const [],
      options: const PlanExportV2Options(
        mode: PlanExportV2Mode.planOnly,
        includeFullReferenceCache: false,
      ),
      routeLegs: [...legs, unrelated],
    );
    final archive = ZipDecoder().decodeBytes(exported.bytes);
    final manifest =
        jsonDecode(utf8.decode(archive.findFile('manifest.json')!.content))
            as Map<String, Object?>;
    expect((manifest['includedContent'] as Map)['routeLegs'], isTrue);
    expect(archive.findFile(planPackageRouteLegsFile), isNotNull);

    final imported = readPlanImportPackageFromBytes(
      exported.bytes,
      sourceName: exported.fileName,
    );
    // The unrelated leg joins no stops of the plan and is dropped.
    expect(imported.routeLegs, hasLength(legs.length));
    final first = imported.routeLegs.first;
    expect(first.shape, legs.first.shape);
    expect(first.maneuvers.single.instruction, '右转');
    expect(
      imported.withReferencedAssetsOnly(includeRecords: false).routeLegs,
      hasLength(legs.length),
    );
  });

  test('packages without legs import as before', () async {
    final plan = await SamplePilgrimageRepository().loadActivePlan();
    final exported = await buildPlanExportV2Package(
      plan: plan,
      visitRecords: const [],
      options: const PlanExportV2Options(
        mode: PlanExportV2Mode.planOnly,
        includeFullReferenceCache: false,
      ),
    );
    final archive = ZipDecoder().decodeBytes(exported.bytes);
    expect(archive.findFile(planPackageRouteLegsFile), isNull);
    final imported = readPlanImportPackageFromBytes(
      exported.bytes,
      sourceName: exported.fileName,
    );
    expect(imported.routeLegs, isEmpty);
  });

  test('an oversized legs file is left out instead of failing', () async {
    final plan = await SamplePilgrimageRepository().loadActivePlan();
    final groups = planGroupBuckets(plan, const {});
    final pairs = [
      for (var index = 0; index < groups.length; index += 1)
        ...routeLegPairs(routeStopsForGroup(groups, index)),
    ];
    List<LatLng> longPath(LatLng from, LatLng to) => [
      from,
      for (var i = 1; i < 1500; i += 1)
        LatLng(
          from.latitude + (to.latitude - from.latitude) * i / 1500,
          from.longitude + (to.longitude - from.longitude) * i / 1500 + 1e-5,
        ),
      to,
    ];
    final legs = [
      for (final (from, to) in pairs)
        CachedRouteLeg(
          from: from,
          to: to,
          shape: longPath(from, to),
          maneuvers: const [],
          distanceKm: 1,
          duration: const Duration(minutes: 12),
          cachedAt: DateTime.utc(2026),
        ),
    ];
    final exported = await buildPlanExportV2Package(
      plan: plan,
      visitRecords: const [],
      options: const PlanExportV2Options(
        mode: PlanExportV2Mode.planOnly,
        includeFullReferenceCache: false,
      ),
      routeLegs: legs,
    );
    final archive = ZipDecoder().decodeBytes(exported.bytes);
    final sizes = {for (final file in archive.files) file.name: file.size};
    final jsonLimit =
        [
          sizes['manifest.json']!,
          sizes['plan.json']!,
        ].reduce((a, b) => a > b ? a : b) +
        1;
    expect(sizes[planPackageRouteLegsFile]!, greaterThan(jsonLimit));

    final imported = readPlanImportPackageFromBytes(
      exported.bytes,
      sourceName: exported.fileName,
      limits: PlanImportLimits(maxJsonBytes: jsonLimit),
    );
    expect(imported.package.plan.points, hasLength(plan.points.length));
    expect(imported.routeLegs, isEmpty);
  });

  test('imported legs must join their stops', () {
    const from = LatLng(34.89, 135.80);
    const to = LatLng(34.891, 135.80);
    CachedRouteLeg leg(List<LatLng> shape, {DateTime? at}) => CachedRouteLeg(
      from: from,
      to: to,
      shape: shape,
      maneuvers: const [],
      distanceKm: 0.1,
      duration: const Duration(minutes: 1),
      cachedAt: at ?? DateTime.utc(2026),
    );
    final now = DateTime.utc(2026, 6);
    expect(importedRouteLeg(leg([from, to]), now: now), isNotNull);
    expect(
      importedRouteLeg(leg([const LatLng(35.5, 135.8), to]), now: now),
      isNull,
    );
    expect(
      importedRouteLeg(leg([from, const LatLng(91, 0), to]), now: now),
      isNull,
    );
    final future = importedRouteLeg(
      leg([from, to], at: DateTime.utc(2099)),
      now: now,
    )!;
    expect(future.cachedAt, now);
  });
}
