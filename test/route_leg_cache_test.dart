import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:latlong2/latlong.dart';
import 'package:miriago/data/sample_pilgrimage_repository.dart';
import 'package:miriago/map/route_leg_cache.dart';
import 'package:miriago/map/valhalla_route_client.dart';
import 'package:miriago/plan/pilgrimage_models.dart';
import 'package:miriago/plan/plan_group_utils.dart';

class _MemoryStore implements RouteLegStore {
  _MemoryStore({this.supported = true});

  final bool supported;
  String? contents;
  var writes = 0;

  @override
  bool get isSupported => supported;

  @override
  Future<String?> read() async => contents;

  @override
  Future<void> write(String value) async {
    writes++;
    contents = value;
  }

  @override
  Future<void> delete() async => contents = null;

  @override
  Future<int> byteCount() async => contents?.length ?? 0;
}

PilgrimagePoint _point(String id, double lat, double lng) =>
    samplePilgrimagePlan.points.first.copyWith(
      id: id,
      position: LatLng(lat, lng),
    );

PlanGroupBucket _group(String id, List<PilgrimagePoint> points) =>
    PlanGroupBucket(id: id, name: id, points: points, completedCount: 0);

/// A Valhalla answer with one leg per consecutive pair: a straight shape
/// with a midpoint, and one maneuver per leg.
String _valhallaAnswer(List<LatLng> stops) {
  final legs = [
    for (var index = 1; index < stops.length; index += 1)
      {
        'shape': encodePolyline6([
          stops[index - 1],
          LatLng(
            (stops[index - 1].latitude + stops[index].latitude) / 2,
            (stops[index - 1].longitude + stops[index].longitude) / 2,
          ),
          stops[index],
        ]),
        'summary': {'length': 0.2, 'time': 150},
        'maneuvers': [
          {
            'type': 10,
            'instruction': 'Turn right.',
            'length': 0.2,
            'begin_shape_index': 0,
            'end_shape_index': 2,
          },
        ],
      },
  ];
  return jsonEncode({
    'trip': {
      'summary': {'length': 0.2 * legs.length, 'time': 150 * legs.length},
      'legs': legs,
    },
  });
}

void main() {
  final a = _point('a', 35.000, 135.000);
  final b = _point('b', 35.002, 135.000);
  final c = _point('c', 35.004, 135.000);
  final d = _point('d', 35.006, 135.000); // next group, close to c
  final far = _point('far', 35.100, 135.000); // next group, far

  test('polyline6 round-trips', () {
    final points = [
      const LatLng(35.123456, 135.654321),
      const LatLng(-12.5, -0.000001),
    ];
    expect(decodePolyline6(encodePolyline6(points)), points);
  });

  test('a close next group starts from the previous group\'s last point', () {
    final groups = [
      _group('one', [a, b, c]),
      _group('two', [d]),
      _group('three', [far]),
    ];
    expect(routeStopsForGroup(groups, 0), [a.position, b.position, c.position]);
    expect(routeStopsForGroup(groups, 1), [c.position, d.position]);
    // Too far from d: only its own (single) point, nothing to route.
    expect(routeStopsForGroup(groups, 2), [far.position]);
  });

  test('long groups are split into overlapping requests', () {
    final stops = [for (var i = 0; i < 45; i += 1) LatLng(35 + i / 1000, 135)];
    final requests = routeLegRequests(stops);
    expect(requests.map((r) => r.length), [20, 20, 7]);
    expect(requests[1].first, requests[0].last);
    final pairs = requests.expand(routeLegPairs).toList();
    expect(pairs, routeLegPairs(stops).toList());
  });

  test('legs are split from a route and kept across loads', () async {
    final stops = [a.position, b.position, c.position];
    final route = ValhallaRouteClient(
      client: MockClient(
        (_) async => http.Response(_valhallaAnswer(stops), 200),
      ),
    );
    final store = _MemoryStore();
    final cache = RouteLegCache(storeOverride: store);
    final result = await cacheGroupRouteLegs(
      groups: [
        _group('one', [a, b, c]),
      ],
      groupIndex: 0,
      client: route,
      baseUrl: 'https://valhalla.example',
      cache: cache,
    );
    expect(result.complete, isTrue);
    expect(result.cached, 2);
    final leg = cache.leg(b.position, c.position)!;
    expect(leg.shape.first, b.position);
    expect(leg.shape.last, c.position);
    expect(leg.maneuvers.single.endShapeIndex, leg.shape.length - 1);
    expect(leg.duration, const Duration(seconds: 150));

    final reloaded = RouteLegCache(storeOverride: store);
    await reloaded.ensureLoaded();
    expect(reloaded.length, 2);
    expect(reloaded.path(a.position, b.position), hasLength(3));
    expect(reloaded.leg(b.position, a.position), isNull);
  });

  test('cached pairs are not requested again; failures are reported', () async {
    var requests = 0;
    var fail = false;
    final route = ValhallaRouteClient(
      client: MockClient((request) async {
        requests++;
        if (fail) return http.Response('busy', 503);
        final body = jsonDecode(request.body) as Map<String, Object?>;
        final stops = [
          for (final location in body['locations'] as List)
            LatLng(
              ((location as Map)['lat'] as num).toDouble(),
              (location['lon'] as num).toDouble(),
            ),
        ];
        return http.Response(_valhallaAnswer(stops), 200);
      }),
    );
    final cache = RouteLegCache(storeOverride: _MemoryStore());
    final groups = [
      _group('one', [a, b]),
    ];
    await cacheGroupRouteLegs(
      groups: groups,
      groupIndex: 0,
      client: route,
      baseUrl: 'https://valhalla.example',
      cache: cache,
    );
    expect(requests, 1);
    await cacheGroupRouteLegs(
      groups: groups,
      groupIndex: 0,
      client: route,
      baseUrl: 'https://valhalla.example',
      cache: cache,
    );
    expect(requests, 1);

    fail = true;
    final moved = [
      _group('one', [a, b.copyWith(position: const LatLng(35.003, 135))]),
    ];
    final result = await cacheGroupRouteLegs(
      groups: moved,
      groupIndex: 0,
      client: route,
      baseUrl: 'https://valhalla.example',
      cache: cache,
    );
    expect(requests, 2);
    expect(result.complete, isFalse);
    expect(result.error, isA<ValhallaRouteException>());
  });

  test('the desktop and web builds keep no legs', () async {
    final store = _MemoryStore(supported: false);
    final cache = RouteLegCache(storeOverride: store);
    await cache.putAll([
      CachedRouteLeg(
        from: a.position,
        to: b.position,
        shape: [a.position, b.position],
        maneuvers: const [],
        distanceKm: 0.2,
        duration: const Duration(minutes: 2),
        cachedAt: DateTime(2026),
      ),
    ]);
    expect(cache.length, 0);
    expect(store.writes, 0);
  });

  test('a damaged file is ignored', () async {
    final store = _MemoryStore()..contents = '{"legs": [{"shape": 1}, "x"]}';
    final cache = RouteLegCache(storeOverride: store);
    await cache.ensureLoaded();
    expect(cache.length, 0);
    expect(cache.isLoaded, isTrue);
  });

  group('offline route from cached legs', () {
    CachedRouteLeg leg(LatLng from, LatLng to) => CachedRouteLeg(
      from: from,
      to: to,
      shape: [
        from,
        LatLng(from.latitude, from.longitude + 0.0005),
        LatLng(to.latitude, to.longitude + 0.0005),
        to,
      ],
      maneuvers: const [
        NavigationManeuver(
          type: 1,
          instruction: 'Head east.',
          distanceKm: 0.05,
          beginShapeIndex: 0,
          endShapeIndex: 1,
        ),
        NavigationManeuver(
          type: 10,
          instruction: 'Turn left.',
          distanceKm: 0.2,
          beginShapeIndex: 1,
          endShapeIndex: 3,
        ),
      ],
      distanceKm: 0.3,
      duration: const Duration(minutes: 4),
      cachedAt: DateTime(2026),
    );

    Future<RouteLegCache> cacheWith(List<CachedRouteLeg> legs) async {
      final cache = RouteLegCache(storeOverride: _MemoryStore());
      await cache.putAll(legs);
      return cache;
    }

    test('joins the nearest cached leg, then follows the next ones', () async {
      final cache = await cacheWith([
        leg(a.position, b.position),
        leg(b.position, c.position),
      ]);
      // Just east of the a→b leg's second point.
      const start = LatLng(35.0001, 135.0008);
      final route = offlineRouteFromCache(
        start: start,
        stops: [b.position, c.position],
        cache: cache,
      )!;
      expect(route.shape.first, start);
      expect(route.shape.last, c.position);
      expect(route.legs, hasLength(2));
      final first = route.legs.first;
      expect(route.shape[first.endShapeIndex], b.position);
      expect(route.legs.last.startShapeIndex, first.endShapeIndex);
      expect(route.maneuvers.first.type, 1);
      expect(route.maneuvers.first.instruction, contains('离线'));
      for (final maneuver in route.maneuvers) {
        expect(maneuver.endShapeIndex, lessThan(route.shape.length));
        expect(
          maneuver.beginShapeIndex,
          lessThanOrEqualTo(maneuver.endShapeIndex),
        );
      }
      // The second leg's own maneuvers come after the first leg's.
      final second = route.legs.last;
      expect(
        route.maneuvers[second.firstManeuverIndex].beginShapeIndex,
        second.startShapeIndex,
      );
    });

    test('walks straight to a near first stop without a cached leg', () async {
      final cache = await cacheWith(const []);
      final route = offlineRouteFromCache(
        start: a.position,
        stops: [b.position],
        cache: cache,
      )!;
      expect(route.shape, [a.position, b.position]);
      expect(route.maneuvers.last.type, 4);
      expect(route.legs.single.distanceKm, closeTo(0.22, 0.01));
    });

    test('gives up when a leg is missing or the start is far', () async {
      final cache = await cacheWith([leg(a.position, b.position)]);
      expect(
        offlineRouteFromCache(
          start: a.position,
          stops: [b.position, c.position],
          cache: cache,
        ),
        isNull,
      );
      expect(
        offlineRouteFromCache(
          start: far.position,
          stops: [b.position],
          cache: cache,
        ),
        isNull,
      );
      // Not loaded yet: nothing to walk.
      expect(
        offlineRouteFromCache(
          start: a.position,
          stops: [b.position],
          cache: RouteLegCache(storeOverride: _MemoryStore()),
        ),
        isNull,
      );
    });
  });
}
