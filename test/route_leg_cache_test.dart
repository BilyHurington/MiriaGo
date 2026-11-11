import 'dart:async';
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
  Object? readError;

  /// Held writes finish only when completed, in any order.
  List<Completer<void>>? heldWrites;

  @override
  bool get isSupported => supported;

  @override
  Future<String?> read() async {
    if (readError case final error?) throw error;
    return contents;
  }

  @override
  Future<void> write(String value) async {
    writes++;
    final held = heldWrites;
    if (held != null) {
      final gate = Completer<void>();
      held.add(gate);
      await gate.future;
    }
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
List<LatLng> _requestedStops(http.Request request) {
  final body = jsonDecode(request.body) as Map<String, Object?>;
  return [
    for (final location in body['locations'] as List)
      LatLng(
        ((location as Map)['lat'] as num).toDouble(),
        (location['lon'] as num).toDouble(),
      ),
  ];
}

CachedRouteLeg _leg(LatLng from, LatLng to, {DateTime? at}) => CachedRouteLeg(
  from: from,
  to: to,
  shape: [from, to],
  maneuvers: const [],
  distanceKm: 0.2,
  duration: const Duration(minutes: 2),
  cachedAt: at ?? DateTime(2026),
);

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
    expect(requests.map((r) => r.length), [10, 10, 10, 10, 9]);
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
        return http.Response(_valhallaAnswer(_requestedStops(request)), 200);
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
      await cache.ensureLoaded();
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
      // Joined on the leg's second segment, between its 2nd and 3rd point.
      const joined = LatLng(35.0001, 135.0005);
      expect(route.shape[1].latitude, closeTo(joined.latitude, 1e-9));
      expect(route.shape[1].longitude, closeTo(joined.longitude, 1e-9));
      expect(first.endShapeIndex, 3);
      expect(first.maneuverCount, 3);
      final joinedManeuvers = route.maneuvers.take(3).toList();
      expect(joinedManeuvers.map((m) => m.type), [1, 8, 4]);
      expect(joinedManeuvers[0].instruction, contains('至道路'));
      expect(joinedManeuvers.map((m) => (m.beginShapeIndex, m.endShapeIndex)), [
        (0, 1),
        (1, 3),
        (3, 3),
      ]);
      // The cut "Turn left." became a neutral continue, with its own length.
      expect(joinedManeuvers[1].instruction, '沿道路继续前行');
      expect(joinedManeuvers[1].distanceKm, closeTo(0.256, 0.005));
      expect(route.legs.last.firstManeuverIndex, 3);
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

    test('joining near the end of a leg still arrives', () async {
      final cache = await cacheWith([leg(a.position, b.position)]);
      const start = LatLng(35.0021, 135.0001);
      final route = offlineRouteFromCache(
        start: start,
        stops: [b.position],
        cache: cache,
      )!;
      expect(route.shape.first, start);
      expect(route.shape.last, b.position);
      expect(route.shape, hasLength(3));
      expect(route.maneuvers.map((m) => m.type), [1, 8, 4]);
      expect(route.maneuvers.last.beginShapeIndex, 2);
    });

    test('no connector when already on the cached path', () async {
      final cache = await cacheWith([leg(a.position, b.position)]);
      const start = LatLng(35.001, 135.0005);
      final route = offlineRouteFromCache(
        start: start,
        stops: [b.position],
        cache: cache,
      )!;
      expect(route.shape.first, start);
      expect(route.maneuvers.first.type, 8);
      expect(route.maneuvers.first.beginShapeIndex, 0);
      expect(route.maneuvers.last.type, 4);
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

  group('review fixes', () {
    final many = [
      for (var i = 0; i < 12; i += 1) _point('m$i', 35 + i / 1000, 135),
    ];

    test('requests stay within the public server\'s 10 stops', () async {
      final sizes = <int>[];
      final route = ValhallaRouteClient(
        client: MockClient((request) async {
          final stops = _requestedStops(request);
          sizes.add(stops.length);
          if (stops.length > 10) {
            return http.Response(
              '{"error_code":150,"error":"Exceeded max locations: 10"}',
              400,
            );
          }
          return http.Response(_valhallaAnswer(stops), 200);
        }),
      );
      final cache = RouteLegCache(storeOverride: _MemoryStore());
      final result = await cacheGroupRouteLegs(
        groups: [_group('one', many)],
        groupIndex: 0,
        client: route,
        baseUrl: 'https://valhalla.example',
        cache: cache,
        requestGap: Duration.zero,
      );
      expect(sizes, [10, 3]);
      expect(result.complete, isTrue);
      expect(result.cached, 11);
    });

    test('a rejected request is retried pair by pair', () async {
      final unreachable = many[4].position;
      final sizes = <int>[];
      final route = ValhallaRouteClient(
        client: MockClient((request) async {
          final stops = _requestedStops(request);
          sizes.add(stops.length);
          if (stops.contains(unreachable)) {
            return http.Response(
              '{"error_code":171,"error":"No suitable edges near location"}',
              400,
            );
          }
          return http.Response(_valhallaAnswer(stops), 200);
        }),
      );
      final cache = RouteLegCache(storeOverride: _MemoryStore());
      final result = await cacheGroupRouteLegs(
        groups: [_group('one', many)],
        groupIndex: 0,
        client: route,
        baseUrl: 'https://valhalla.example',
        cache: cache,
        requestGap: Duration.zero,
      );
      // The first request fails, then its 9 pairs one by one, then the rest.
      expect(sizes, [10, 2, 2, 2, 2, 2, 2, 2, 2, 2, 3]);
      expect(result.cached, 9);
      expect(result.complete, isFalse);
      expect(result.error, isA<ValhallaRouteException>());
      expect(cache.leg(many[3].position, many[4].position), isNull);
      expect(cache.leg(many[5].position, many[6].position), isNotNull);
    });

    test('caching stops when the service cannot be reached', () async {
      var requests = 0;
      final route = ValhallaRouteClient(
        client: MockClient((_) async {
          requests++;
          return http.Response('slow down', 429);
        }),
      );
      final result = await cacheGroupRouteLegs(
        groups: [_group('one', many)],
        groupIndex: 0,
        client: route,
        baseUrl: 'https://valhalla.example',
        cache: RouteLegCache(storeOverride: _MemoryStore()),
        requestGap: Duration.zero,
      );
      expect(requests, 1);
      expect(result.cached, 0);
      expect((result.error! as ValhallaRouteException).unreachable, isTrue);
    });

    test('writes are saved in order with the latest legs', () async {
      final store = _MemoryStore()..heldWrites = [];
      final cache = RouteLegCache(storeOverride: store);
      final first = cache.putAll([_leg(a.position, b.position)]);
      final second = cache.putAll([_leg(b.position, c.position)]);
      await pumpEventQueue();
      // The second write waits for the first.
      expect(store.heldWrites, hasLength(1));
      store.heldWrites!.first.complete();
      await pumpEventQueue();
      expect(store.heldWrites, hasLength(2));
      store.heldWrites!.last.complete();
      await Future.wait([first, second]);
      final reloaded = RouteLegCache(storeOverride: store..heldWrites = null);
      await reloaded.ensureLoaded();
      expect(reloaded.length, 2);
    });

    test('the oldest legs are dropped beyond the limit', () async {
      final store = _MemoryStore();
      final cache = RouteLegCache(storeOverride: store, maxLegs: 2);
      await cache.putAll([
        _leg(a.position, b.position, at: DateTime(2026, 1, 2)),
        _leg(b.position, c.position, at: DateTime(2026, 1, 1)),
      ]);
      await cache.putAll([
        _leg(c.position, d.position, at: DateTime(2026, 1, 3)),
      ]);
      expect(cache.length, 2);
      expect(cache.leg(b.position, c.position), isNull);
      expect(cache.leg(a.position, b.position), isNotNull);
    });

    test('a file of another version is discarded', () async {
      final store = _MemoryStore()
        ..contents = jsonEncode({
          'version': 99,
          'legs': [_leg(a.position, b.position).toJson()],
        });
      final cache = RouteLegCache(storeOverride: store);
      await cache.ensureLoaded();
      expect(cache.isLoaded, isTrue);
      expect(cache.length, 0);
    });

    test('an unreadable file is kept, and read again later', () async {
      final store = _MemoryStore()
        ..contents = 'kept'
        ..readError = const FileSystemLikeException();
      final cache = RouteLegCache(storeOverride: store);
      await cache.ensureLoaded();
      expect(cache.isLoaded, isFalse);
      await expectLater(
        cache.putAll([_leg(a.position, b.position)]),
        throwsStateError,
      );
      expect(store.contents, 'kept');

      store
        ..readError = null
        ..contents = jsonEncode({
          'version': 1,
          'legs': [_leg(a.position, b.position).toJson()],
        });
      await cache.ensureLoaded();
      expect(cache.isLoaded, isTrue);
      expect(cache.length, 1);
    });

    test('a route without one leg per pair is rejected', () {
      final route = NavigationRoute(
        shape: [a.position, b.position],
        maneuvers: const [],
        distanceKm: 0.2,
        duration: const Duration(minutes: 2),
      );
      expect(
        () => legsFromRoute(route, [a.position, b.position, c.position]),
        throwsFormatException,
      );
    });

    test('maneuvers survive a save and load', () async {
      final store = _MemoryStore();
      const maneuver = NavigationManeuver(
        type: 10,
        instruction: '右转',
        distanceKm: 0.125,
        beginShapeIndex: 0,
        endShapeIndex: 1,
      );
      await RouteLegCache(storeOverride: store).putAll([
        CachedRouteLeg(
          from: a.position,
          to: b.position,
          shape: [a.position, b.position],
          maneuvers: const [maneuver],
          distanceKm: 0.2,
          duration: const Duration(minutes: 3),
          cachedAt: DateTime.utc(2026, 5, 1),
        ),
      ]);
      final reloaded = RouteLegCache(storeOverride: store);
      await reloaded.ensureLoaded();
      final leg = reloaded.leg(a.position, b.position)!;
      final loaded = leg.maneuvers.single;
      expect(loaded.type, maneuver.type);
      expect(loaded.instruction, maneuver.instruction);
      expect(loaded.distanceKm, maneuver.distanceKm);
      expect(loaded.beginShapeIndex, 0);
      expect(loaded.endShapeIndex, 1);
      expect(leg.cachedAt, DateTime.utc(2026, 5, 1));
      expect(leg.duration, const Duration(minutes: 3));
    });
  });
}

class FileSystemLikeException implements Exception {
  const FileSystemLikeException();
}
