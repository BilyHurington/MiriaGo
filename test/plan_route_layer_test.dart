import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:miriago/data/sample_pilgrimage_repository.dart';
import 'package:miriago/map/plan_route_layer.dart';
import 'package:miriago/plan/pilgrimage_models.dart';
import 'package:miriago/plan/plan_group_utils.dart';

PilgrimagePoint _point(String id, double lat, double lng, {int? order}) =>
    samplePilgrimagePlan.points.first.copyWith(
      id: id,
      position: LatLng(lat, lng),
      groupOrderIndex: order,
    );

PlanGroupBucket _group(String id, List<PilgrimagePoint> points) =>
    PlanGroupBucket(id: id, name: id, points: points, completedCount: 0);

void main() {
  // About 1.1 km apart in latitude per 0.01 degree.
  final a1 = _point('a1', 35.000, 135.000);
  final a2 = _point('a2', 35.002, 135.000);
  final b1 = _point('b1', 35.010, 135.000); // 0.89 km after a2
  final b2 = _point('b2', 35.012, 135.000);
  final c1 = _point('c1', 35.050, 135.000); // 4.2 km after b2

  test('joins each group in order and only close groups', () {
    final route = buildPlanRoute([
      _group('a', [a1, a2]),
      _group('b', [b1, b2]),
      _group('c', [c1]),
    ], completedPointIds: const {});

    final within = route.segments
        .where((s) => s.kind == PlanRouteSegmentKind.withinGroup)
        .map((s) => (s.from, s.to))
        .toList();
    expect(within, [(a1.position, a2.position), (b1.position, b2.position)]);
    final between = route.segments
        .where((s) => s.kind == PlanRouteSegmentKind.betweenGroups)
        .toList();
    expect(between, hasLength(1));
    expect(between.single.from, a2.position);
    expect(between.single.to, b1.position);
    expect(route.labels.map((l) => l.order), [1, 2, 1, 2, 1]);
  });

  test('ungrouped points and points without coordinates are left out', () {
    final pending = _point(
      'p',
      0,
      0,
    ).copyWith(position: PilgrimagePoint.pendingPosition);
    final route = buildPlanRoute([
      _group('a', [a1, pending, a2]),
      PlanGroupBucket(
        id: 'ungrouped',
        name: '待整理',
        points: [b1, b2],
        completedCount: 0,
        isUngrouped: true,
      ),
    ], completedPointIds: const {});
    expect(route.segments, hasLength(1));
    expect(route.labels, hasLength(2));
  });

  test('uses a known walking path and marks visited segments', () {
    final path = [a1.position, const LatLng(35.001, 135.001), a2.position];
    final route = buildPlanRoute(
      [
        _group('a', [a1, a2]),
        _group('b', [b1, b2]),
      ],
      completedPointIds: {'a1', 'a2'},
      legLookup: (from, to) => from == a1.position ? path : null,
    );
    final first = route.segments.first;
    expect(first.followsStreets, isTrue);
    expect(first.points, path);
    expect(first.done, isTrue);
    final between = route.segments[1];
    expect(between.followsStreets, isFalse);
    expect(between.points, [a2.position, b1.position]);
    expect(between.done, isFalse);
    expect(route.labels.first.done, isTrue);
  });

  test('groups need not be joined', () {
    final route = buildPlanRoute(
      [
        _group('a', [a1, a2]),
        _group('b', [b1, b2]),
      ],
      completedPointIds: const {},
      connectGroups: false,
    );
    expect(
      route.segments.where((s) => s.kind == PlanRouteSegmentKind.betweenGroups),
      isEmpty,
    );
  });

  testWidgets('numbers show from zoom 16, only on points drawn alone', (
    tester,
  ) async {
    final route = buildPlanRoute([
      _group('a', [a1, a2]),
    ], completedPointIds: const {});
    Future<void> pump(double zoom, Set<String>? shown) => tester.pumpWidget(
      MaterialApp(
        key: UniqueKey(),
        home: FlutterMap(
          options: MapOptions(initialCenter: a1.position, initialZoom: zoom),
          children: [
            PlanRouteOrderLabels(
              route: route,
              markerSize: 38,
              shownPointIds: shown,
            ),
          ],
        ),
      ),
    );

    await pump(15, null);
    expect(find.text('1'), findsNothing);

    await pump(16, null);
    expect(find.text('1'), findsOneWidget);
    expect(find.text('2'), findsOneWidget);

    // a2 is hidden or inside a cluster.
    await pump(16, {'a1'});
    expect(find.text('1'), findsOneWidget);
    expect(find.text('2'), findsNothing);
  });

  testWidgets('two-digit numbers fit and are white on any colour', (
    tester,
  ) async {
    final points = [
      for (var i = 0; i < 12; i += 1)
        _point('p$i', 35 + i * 0.0004, 135 + (i.isEven ? 0 : 0.0004)),
    ];
    final route = buildPlanRoute(
      [_group('a', points)],
      completedPointIds: const {},
      // A light colour, like the plan page's accent.
      colorAt: (_) => const Color(0xFF7FD1C7),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: FlutterMap(
          options: MapOptions(
            initialCenter: points[6].position,
            initialZoom: 17,
          ),
          children: [PlanRouteOrderLabels(route: route, markerSize: 38)],
        ),
      ),
    );
    expect(tester.takeException(), isNull);
    for (final number in ['10', '11', '12']) {
      final text = tester.widget<Text>(find.text(number));
      expect(text.style?.color, Colors.white);
      // The number stays inside its badge.
      final badge = tester.getRect(
        find.ancestor(
          of: find.text(number),
          matching: find.byType(DecoratedBox),
        ),
      );
      final label = tester.getRect(find.text(number));
      expect(badge.contains(label.topLeft), isTrue);
      expect(
        badge.contains(label.bottomRight - const Offset(0.01, 0.01)),
        isTrue,
      );
    }
  });
}
