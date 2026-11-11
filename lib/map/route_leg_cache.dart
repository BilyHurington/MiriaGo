import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:latlong2/latlong.dart';

import '../plan/pilgrimage_models.dart';
import '../plan/plan_group_utils.dart';
import 'plan_route_layer.dart';
import 'route_leg_store_stub.dart'
    if (dart.library.io) 'route_leg_store_io.dart'
    as store;
import 'valhalla_route_client.dart';

/// The walking path between two consecutive stops, kept so the itinerary
/// and navigation work without a network connection.
@immutable
class CachedRouteLeg {
  const CachedRouteLeg({
    required this.from,
    required this.to,
    required this.shape,
    required this.maneuvers,
    required this.distanceKm,
    required this.duration,
    required this.cachedAt,
  });

  final LatLng from;
  final LatLng to;
  final List<LatLng> shape;

  /// Shape indexes are relative to [shape].
  final List<NavigationManeuver> maneuvers;
  final double distanceKm;
  final Duration duration;
  final DateTime cachedAt;

  /// A one-leg route for navigation.
  NavigationRoute toRoute() => NavigationRoute(
    shape: shape,
    maneuvers: maneuvers,
    distanceKm: distanceKm,
    duration: duration,
  );

  Map<String, Object?> toJson() => {
    'from': [from.latitude, from.longitude],
    'to': [to.latitude, to.longitude],
    'shape': encodePolyline6(shape),
    'maneuvers': [
      for (final maneuver in maneuvers)
        {
          'type': maneuver.type,
          'instruction': maneuver.instruction,
          'distanceKm': maneuver.distanceKm,
          'begin': maneuver.beginShapeIndex,
          'end': maneuver.endShapeIndex,
        },
    ],
    'distanceKm': distanceKm,
    'durationSeconds': duration.inSeconds,
    'cachedAt': cachedAt.toUtc().toIso8601String(),
  };

  /// Null when [json] is not a valid leg (an older or damaged file).
  static CachedRouteLeg? tryParse(Object? json) {
    try {
      if (json is! Map) return null;
      LatLng point(Object? value) {
        final list = value as List;
        return LatLng((list[0] as num).toDouble(), (list[1] as num).toDouble());
      }

      final shape = decodePolyline6(json['shape'] as String);
      if (shape.length < 2) return null;
      final last = shape.length - 1;
      return CachedRouteLeg(
        from: point(json['from']),
        to: point(json['to']),
        shape: List.unmodifiable(shape),
        maneuvers: List.unmodifiable([
          for (final raw in json['maneuvers'] as List)
            NavigationManeuver(
              type: ((raw as Map)['type'] as num).toInt(),
              instruction: raw['instruction'] as String,
              distanceKm: (raw['distanceKm'] as num).toDouble(),
              beginShapeIndex: (raw['begin'] as num).toInt().clamp(0, last),
              endShapeIndex: (raw['end'] as num).toInt().clamp(0, last),
            ),
        ]),
        distanceKm: (json['distanceKm'] as num).toDouble(),
        duration: Duration(seconds: (json['durationSeconds'] as num).toInt()),
        cachedAt: DateTime.parse(json['cachedAt'] as String),
      );
    } on Object {
      return null;
    }
  }
}

/// Identifies a leg by its two ends, rounded to about a metre: a moved point
/// or a reordered group simply asks for different legs, so a cached leg is
/// never used for the wrong stops.
String routeLegKey(LatLng from, LatLng to) =>
    '${_coordinate(from)}>${_coordinate(to)}';

String _coordinate(LatLng point) =>
    '${point.latitude.toStringAsFixed(5)},${point.longitude.toStringAsFixed(5)}';

/// The legs Valhalla returned for consecutive [stops], one per pair.
///
/// Throws a [FormatException] when the route does not have one leg per pair.
List<CachedRouteLeg> legsFromRoute(
  NavigationRoute route,
  List<LatLng> stops, {
  DateTime? now,
}) {
  final legs = route.legs;
  if (legs.length != stops.length - 1) {
    throw FormatException(
      'Expected ${stops.length - 1} route legs, got ${legs.length}',
    );
  }
  final cachedAt = now ?? DateTime.now();
  return [
    for (var index = 0; index < legs.length; index += 1)
      _legFrom(route, legs[index], stops[index], stops[index + 1], cachedAt),
  ];
}

CachedRouteLeg _legFrom(
  NavigationRoute route,
  NavigationLeg leg,
  LatLng from,
  LatLng to,
  DateTime cachedAt,
) {
  final start = leg.startShapeIndex;
  final end = leg.endShapeIndex.clamp(start, route.shape.length - 1);
  final shape = route.shape.sublist(start, end + 1);
  final last = shape.length - 1;
  return CachedRouteLeg(
    from: from,
    to: to,
    shape: List.unmodifiable(shape.length >= 2 ? shape : [from, to]),
    maneuvers: List.unmodifiable([
      for (final maneuver in route.maneuvers.sublist(
        leg.firstManeuverIndex,
        leg.endManeuverIndex,
      ))
        NavigationManeuver(
          type: maneuver.type,
          instruction: maneuver.instruction,
          distanceKm: maneuver.distanceKm,
          beginShapeIndex: (maneuver.beginShapeIndex - start).clamp(0, last),
          endShapeIndex: (maneuver.endShapeIndex - start).clamp(0, last),
        ),
    ]),
    distanceKm: leg.distanceKm,
    duration: leg.duration,
    cachedAt: cachedAt,
  );
}

/// The stops of a group's walking route in plan order, preceded by the
/// previous group's last point when the map joins the two groups (within
/// [planRouteGroupGapMeters]). Ungrouped points have no order.
List<LatLng> routeStopsForGroup(List<PlanGroupBucket> groups, int groupIndex) {
  final group = groups[groupIndex];
  if (group.isUngrouped) return const [];
  final stops = [
    for (final point in group.points)
      if (point.hasCoordinate) point.position,
  ];
  if (stops.isEmpty) return const [];
  for (var index = groupIndex - 1; index >= 0; index -= 1) {
    final previous = groups[index];
    if (previous.isUngrouped) continue;
    final positioned = previous.points.where((point) => point.hasCoordinate);
    if (positioned.isEmpty) continue;
    final end = positioned.last.position;
    if (const Distance().as(LengthUnit.Meter, end, stops.first) <=
        planRouteGroupGapMeters) {
      stops.insert(0, end);
    }
    break;
  }
  return stops;
}

/// Most locations the public Valhalla server accepts in one request.
const routeLegRequestMaxStops = 10;

/// [stops] split into routing requests of at most [chunkSize] stops that
/// overlap by one, so every consecutive pair is in exactly one request.
List<List<LatLng>> routeLegRequests(
  List<LatLng> stops, {
  int chunkSize = routeLegRequestMaxStops,
}) {
  assert(chunkSize >= 2, 'A request needs at least two stops');
  if (stops.length < 2) return const [];
  return [
    for (var start = 0; start < stops.length - 1; start += chunkSize - 1)
      stops.sublist(start, (start + chunkSize).clamp(0, stops.length)),
  ];
}

/// Consecutive pairs of [stops].
Iterable<(LatLng, LatLng)> routeLegPairs(List<LatLng> stops) sync* {
  for (var index = 1; index < stops.length; index += 1) {
    yield (stops[index - 1], stops[index]);
  }
}

/// Format of the stored file; a file of another version is discarded (its
/// instructions may be worded by older rules).
const _routeLegFileVersion = 1;

/// Most legs kept; the oldest are dropped beyond it.
const routeLegCacheMaxLegs = 3000;

/// Above this many legs (or characters when reading), the file is encoded
/// or decoded off the UI thread.
const _backgroundCodecThreshold = 200;

/// Cached walking legs, kept in one file in the app's storage. Only phones
/// keep them: the desktop app is not taken along on a pilgrimage, so it
/// neither stores nor offers them ([isSupported]).
class RouteLegCache extends ChangeNotifier {
  RouteLegCache({
    RouteLegStore? storeOverride,
    this.maxLegs = routeLegCacheMaxLegs,
  }) : _store = storeOverride ?? const _DefaultRouteLegStore();

  static final instance = RouteLegCache();

  final RouteLegStore _store;
  final int maxLegs;
  final _legs = <String, CachedRouteLeg>{};
  Future<void>? _loading;
  var _loaded = false;

  /// Writes and deletes run one after another, in call order.
  Future<void> _writing = Future.value();

  bool get isSupported => _store.isSupported;
  bool get isLoaded => _loaded;
  int get length => _legs.length;

  /// Grows with every change, so dependants can tell when to recompute.
  int get revision => _revision;
  var _revision = 0;

  @override
  void notifyListeners() {
    _revision += 1;
    super.notifyListeners();
  }

  /// Loads the stored legs once; later calls wait for the same load. When
  /// the file cannot be read (as opposed to being damaged), the cache stays
  /// unloaded, refuses writes, and the next call tries again.
  Future<void> ensureLoaded() {
    if (_loaded || !isSupported) return Future.value();
    return _loading ??= () async {
      try {
        final String? raw;
        try {
          raw = await _store.read();
        } on Object catch (error) {
          debugPrint('Route leg cache could not be read: $error');
          return;
        }
        if (raw != null) {
          try {
            final legs = raw.length > _backgroundCodecThreshold * 1000
                ? await compute(_decodeRouteLegs, raw)
                : _decodeRouteLegs(raw);
            for (final leg in legs) {
              _legs[routeLegKey(leg.from, leg.to)] = leg;
            }
          } on Object catch (error) {
            debugPrint('Route leg cache was discarded: $error');
          }
        }
        _loaded = true;
        notifyListeners();
      } finally {
        _loading = null;
      }
    }();
  }

  CachedRouteLeg? leg(LatLng from, LatLng to) => _legs[routeLegKey(from, to)];

  /// Cached legs that end at [to] (any start).
  Iterable<CachedRouteLeg> legsEndingAt(LatLng to) {
    final suffix = '>${_coordinate(to)}';
    return _legs.entries
        .where((entry) => entry.key.endsWith(suffix))
        .map((entry) => entry.value);
  }

  /// The walking path for [PlanRouteLegLookup].
  List<LatLng>? path(LatLng from, LatLng to) => leg(from, to)?.shape;

  bool hasAll(Iterable<(LatLng, LatLng)> pairs) =>
      pairs.every((pair) => _legs.containsKey(routeLegKey(pair.$1, pair.$2)));

  /// Adds [legs] and saves the file. Throws when the stored file could not
  /// be read (saving would replace it) or written.
  Future<void> putAll(Iterable<CachedRouteLeg> legs) async {
    if (!isSupported) return;
    final added = legs.toList(growable: false);
    if (added.isEmpty) return;
    await ensureLoaded();
    if (!_loaded) {
      throw StateError('Route leg cache could not be read');
    }
    for (final leg in added) {
      final key = routeLegKey(leg.from, leg.to);
      // Re-inserted, so the map's order stays oldest first.
      _legs.remove(key);
      _legs[key] = leg;
    }
    _evictOldest();
    try {
      await _enqueue(_save);
    } finally {
      notifyListeners();
    }
  }

  Future<void> clear() async {
    if (!isSupported) return;
    await ensureLoaded();
    _legs.clear();
    try {
      await _enqueue(_store.delete);
    } finally {
      notifyListeners();
    }
  }

  /// Approximate size on disk.
  Future<int> byteCount() => isSupported ? _store.byteCount() : Future.value(0);

  void _evictOldest() {
    final excess = _legs.length - maxLegs;
    if (excess <= 0) return;
    final oldest =
        (_legs.entries.toList()
              ..sort((a, b) => a.value.cachedAt.compareTo(b.value.cachedAt)))
            .take(excess)
            .map((entry) => entry.key)
            .toList(growable: false);
    oldest.forEach(_legs.remove);
  }

  Future<void> _enqueue(Future<void> Function() action) {
    final next = _writing.then((_) => action());
    // A failed write must not block later ones.
    _writing = next.catchError((Object _) {});
    return next;
  }

  /// Encodes the legs as they are when the write starts, so queued writes
  /// always store the latest state.
  Future<void> _save() async {
    final legs = _legs.values.toList(growable: false);
    final contents = legs.length > _backgroundCodecThreshold
        ? await compute(_encodeRouteLegs, legs)
        : _encodeRouteLegs(legs);
    await _store.write(contents);
  }
}

String _encodeRouteLegs(List<CachedRouteLeg> legs) => jsonEncode({
  'version': _routeLegFileVersion,
  'legs': [for (final leg in legs) leg.toJson()],
});

/// Throws a [FormatException] for a file of another version; damaged legs
/// are skipped.
List<CachedRouteLeg> _decodeRouteLegs(String raw) {
  final decoded = jsonDecode(raw);
  if (decoded is! Map || decoded['version'] != _routeLegFileVersion) {
    throw const FormatException('Unknown route leg file version');
  }
  final legs = [
    for (final entry in decoded['legs'] as List)
      ?CachedRouteLeg.tryParse(entry),
  ];
  // Oldest first, matching how [RouteLegCache] orders its map.
  legs.sort((a, b) => a.cachedAt.compareTo(b.cachedAt));
  return legs;
}

/// Where [RouteLegCache] keeps its file; replaced in tests.
abstract interface class RouteLegStore {
  bool get isSupported;
  Future<String?> read();
  Future<void> write(String contents);
  Future<void> delete();
  Future<int> byteCount();
}

class _DefaultRouteLegStore implements RouteLegStore {
  const _DefaultRouteLegStore();

  @override
  bool get isSupported => store.routeLegStoreSupported;

  @override
  Future<String?> read() => store.readRouteLegs();

  @override
  Future<void> write(String contents) => store.writeRouteLegs(contents);

  @override
  Future<void> delete() => store.deleteRouteLegs();

  @override
  Future<int> byteCount() => store.routeLegsByteCount();
}

/// The consecutive stop pairs of every group's walking route in [plan]
/// (see [routeStopsForGroup]).
Set<String> planRouteLegKeys(PilgrimagePlan plan) {
  final groups = planGroupBuckets(plan, const {});
  return {
    for (var index = 0; index < groups.length; index += 1)
      for (final (from, to) in routeLegPairs(routeStopsForGroup(groups, index)))
        routeLegKey(from, to),
  };
}

/// The cached legs [plan] uses, for sharing with its package.
List<CachedRouteLeg> planRouteLegs(PilgrimagePlan plan, RouteLegCache cache) {
  if (!cache.isSupported || !cache.isLoaded) return const [];
  final groups = planGroupBuckets(plan, const {});
  return [
    for (var index = 0; index < groups.length; index += 1)
      for (final (from, to) in routeLegPairs(routeStopsForGroup(groups, index)))
        ?cache.leg(from, to),
  ];
}

/// [leg] as kept when it comes from someone else's package, or null when
/// it does not plausibly join its stops: coordinates out of range, or a
/// path that starts or ends far from them. Its age is capped at [now], so
/// a future date cannot keep it from being dropped when the cache is full.
CachedRouteLeg? importedRouteLeg(CachedRouteLeg leg, {DateTime? now}) {
  const distance = Distance();
  bool valid(LatLng point) =>
      point.latitude.abs() <= 90 && point.longitude.abs() <= 180;
  if (leg.shape.length < 2 || !leg.shape.every(valid)) return null;
  if (distance.as(LengthUnit.Meter, leg.shape.first, leg.from) > 200 ||
      distance.as(LengthUnit.Meter, leg.shape.last, leg.to) > 200) {
    return null;
  }
  final limit = now ?? DateTime.now();
  if (!leg.cachedAt.isAfter(limit)) return leg;
  return CachedRouteLeg(
    from: leg.from,
    to: leg.to,
    shape: leg.shape,
    maneuvers: leg.maneuvers,
    distanceKm: leg.distanceKm,
    duration: leg.duration,
    cachedAt: limit,
  );
}

/// [legs] in the format of the cache file (also used in plan packages).
String encodeRouteLegs(List<CachedRouteLeg> legs) => _encodeRouteLegs(legs);

/// Legs read from [encodeRouteLegs]; empty when [source] is not such a
/// file.
List<CachedRouteLeg> decodeRouteLegs(String source) {
  try {
    return _decodeRouteLegs(source);
  } on Object {
    return const [];
  }
}

/// Polyline6, the format Valhalla returns shapes in.
String encodePolyline6(List<LatLng> points) {
  final buffer = StringBuffer();
  var lastLat = 0;
  var lastLng = 0;
  void encode(int value) {
    var current = value < 0 ? ~(value << 1) : value << 1;
    while (current >= 0x20) {
      buffer.writeCharCode((0x20 | (current & 0x1f)) + 63);
      current >>= 5;
    }
    buffer.writeCharCode(current + 63);
  }

  for (final point in points) {
    final lat = (point.latitude * 1e6).round();
    final lng = (point.longitude * 1e6).round();
    encode(lat - lastLat);
    encode(lng - lastLng);
    lastLat = lat;
    lastLng = lng;
  }
  return buffer.toString();
}

/// What [cacheGroupRouteLegs] did.
class GroupRouteCacheResult {
  const GroupRouteCacheResult({
    required this.requested,
    required this.cached,
    this.error,
  });

  /// Legs the group needs.
  final int requested;

  /// Legs now cached (including those that already were).
  final int cached;

  /// The first failure, if any request failed.
  final Object? error;

  bool get complete => error == null && cached >= requested;
}

/// Fetches and caches the walking legs of one group (see
/// [routeStopsForGroup]). Requests run one after another, [requestGap]
/// apart, and pairs already cached are not requested again, so a retry only
/// fetches what is missing. A request the service rejects (a stop it cannot
/// reach, or too many stops for a self-hosted server) is retried pair by
/// pair, so the other legs are still cached; when the service cannot be
/// reached, caching stops.
Future<GroupRouteCacheResult> cacheGroupRouteLegs({
  required List<PlanGroupBucket> groups,
  required int groupIndex,
  required ValhallaRouteClient client,
  required String baseUrl,
  RouteLegCache? cache,
  bool Function()? isCancelled,
  Duration requestGap = const Duration(milliseconds: 300),
}) async {
  final legCache = cache ?? RouteLegCache.instance;
  await legCache.ensureLoaded();
  final stops = routeStopsForGroup(groups, groupIndex);
  final pairs = routeLegPairs(stops).toList(growable: false);
  if (!legCache.isSupported || pairs.isEmpty) {
    return GroupRouteCacheResult(requested: pairs.length, cached: 0);
  }
  Object? error;
  var requested = false;
  bool cancelled() => isCancelled?.call() ?? false;

  /// False when caching should stop.
  Future<bool> fetch(List<LatLng> request) async {
    if (requested && requestGap > Duration.zero) {
      await Future<void>.delayed(requestGap);
    }
    requested = true;
    try {
      final route = await client.route(baseUrl: baseUrl, locations: request);
      await legCache.putAll(legsFromRoute(route, request));
      return true;
    } on ValhallaRouteException catch (caught) {
      if (caught.unreachable) {
        error = caught;
        return false;
      }
      if (request.length > 2) {
        for (final (from, to) in routeLegPairs(request)) {
          if (cancelled()) return false;
          if (legCache.leg(from, to) != null) continue;
          if (!await fetch([from, to])) return false;
        }
      } else {
        error ??= caught;
      }
      return true;
    } on Object catch (caught) {
      // A malformed answer, or the cache cannot be saved.
      error ??= caught;
      return caught is FormatException;
    }
  }

  for (final request in routeLegRequests(stops)) {
    if (cancelled()) break;
    if (legCache.hasAll(routeLegPairs(request))) continue;
    if (!await fetch(request)) break;
  }
  final cached = pairs
      .where((pair) => legCache.leg(pair.$1, pair.$2) != null)
      .length;
  return GroupRouteCacheResult(
    requested: pairs.length,
    cached: cached,
    error: error,
  );
}

/// Farthest straight walk accepted from the current position to the first
/// target when no cached leg leads there; farther away the offline route is
/// too rough and navigation reports the failure instead.
const offlineStraightConnectorMeters = 2000.0;

/// A walking route from [start] through [stops] built only from cached legs,
/// for when the routing service cannot be reached. The first target is
/// joined from [start] by a straight line to the nearest point of a cached
/// leg that ends there (then that leg's remainder), or by a straight line
/// when it is near; every later pair of stops needs its cached leg. Null
/// when that is not possible.
NavigationRoute? offlineRouteFromCache({
  required LatLng start,
  required List<LatLng> stops,
  required RouteLegCache cache,
}) {
  if (stops.isEmpty || !cache.isSupported || !cache.isLoaded) return null;
  final shape = <LatLng>[];
  final maneuvers = <NavigationManeuver>[];
  final legs = <NavigationLeg>[];

  void addLeg(
    List<LatLng> legShape,
    List<NavigationManeuver> legManeuvers,
    double distanceKm,
    Duration duration,
  ) {
    final offset = shape.isEmpty ? 0 : shape.length - 1;
    if (shape.isEmpty) {
      shape.addAll(legShape);
    } else {
      shape.addAll(legShape.skip(1));
    }
    final firstManeuver = maneuvers.length;
    for (final maneuver in legManeuvers) {
      maneuvers.add(
        NavigationManeuver(
          type: maneuver.type,
          instruction: maneuver.instruction,
          distanceKm: maneuver.distanceKm,
          beginShapeIndex: offset + maneuver.beginShapeIndex,
          endShapeIndex: offset + maneuver.endShapeIndex,
        ),
      );
    }
    legs.add(
      NavigationLeg(
        startShapeIndex: offset,
        endShapeIndex: shape.length - 1,
        firstManeuverIndex: firstManeuver,
        maneuverCount: maneuvers.length - firstManeuver,
        distanceKm: distanceKm,
        duration: duration,
      ),
    );
  }

  final first = _firstOfflineLeg(start, stops.first, cache);
  if (first == null) return null;
  addLeg(first.shape, first.maneuvers, first.distanceKm, first.duration);

  for (var index = 1; index < stops.length; index += 1) {
    final leg = cache.leg(stops[index - 1], stops[index]);
    if (leg == null) return null;
    addLeg(leg.shape, leg.maneuvers, leg.distanceKm, leg.duration);
  }
  final totalKm = legs.fold<double>(0, (sum, leg) => sum + leg.distanceKm);
  final totalTime = legs.fold<Duration>(
    Duration.zero,
    (sum, leg) => sum + leg.duration,
  );
  return NavigationRoute(
    shape: List.unmodifiable(shape),
    maneuvers: List.unmodifiable(maneuvers),
    distanceKm: totalKm,
    duration: totalTime,
    legs: List.unmodifiable(legs),
  );
}

/// Walking speed used to estimate straight offline connectors.
const _walkingMetersPerSecond = 1.3;

/// Closer than this to a cached leg, no straight connector is added.
const _connectorMinMeters = 5.0;

/// Valhalla's arrival maneuvers: destination, on the right, on the left.
const _arrivalManeuverTypes = {4, 5, 6};

/// Valhalla's "continue" maneuver.
const _continueManeuverType = 8;

typedef _OfflineLeg = ({
  List<LatLng> shape,
  List<NavigationManeuver> maneuvers,
  double distanceKm,
  Duration duration,
});

_OfflineLeg? _firstOfflineLeg(
  LatLng start,
  LatLng target,
  RouteLegCache cache,
) {
  const distance = Distance();

  // Join the nearest cached leg that leads to the target, at the closest
  // point of its path.
  ({CachedRouteLeg leg, int segment, LatLng point, double meters})? best;
  for (final leg in cache.legsEndingAt(target)) {
    final shape = leg.shape;
    for (var index = 0; index + 1 < shape.length; index += 1) {
      final point = _closestOnSegment(start, shape[index], shape[index + 1]);
      final meters = distance.as(LengthUnit.Meter, start, point);
      if (best == null || meters < best.meters) {
        best = (leg: leg, segment: index, point: point, meters: meters);
      }
    }
  }
  final directMeters = distance.as(LengthUnit.Meter, start, target);
  if (best != null && best.meters < directMeters) {
    if (best.meters > offlineStraightConnectorMeters) return null;
    return _joinCachedLeg(
      start,
      best.leg,
      best.segment,
      best.point,
      best.meters,
    );
  }
  if (directMeters > offlineStraightConnectorMeters) return null;
  return (
    shape: [start, target],
    maneuvers: [
      NavigationManeuver(
        type: 1,
        instruction: '直线前往目的地',
        distanceKm: directMeters / 1000,
        beginShapeIndex: 0,
        endShapeIndex: 1,
      ),
      const NavigationManeuver(
        type: 4,
        instruction: '到达终点',
        distanceKm: 0,
        beginShapeIndex: 1,
        endShapeIndex: 1,
      ),
    ],
    distanceKm: directMeters / 1000,
    duration: Duration(
      seconds: (directMeters / _walkingMetersPerSecond).round(),
    ),
  );
}

/// [leg] from [point] (on its segment [segment]) to its end, reached from
/// [start] by a straight connector unless already on it.
_OfflineLeg _joinCachedLeg(
  LatLng start,
  CachedRouteLeg leg,
  int segment,
  LatLng point,
  double connectorMeters,
) {
  final legShape = leg.shape;
  // rest[0] is [point]; rest[k] is legShape[segment + k] for k >= 1, unless
  // [point] is that vertex already.
  final skipNext = point == legShape[segment + 1];
  final rest = [point, ...legShape.skip(segment + (skipNext ? 2 : 1))];
  final shift = skipNext ? 1 : 0;
  final connector = connectorMeters >= _connectorMinMeters;
  final offset = connector ? 1 : 0;
  final shape = [if (connector) start, ...rest];
  final last = shape.length - 1;
  int toShape(int legIndex) =>
      ((legIndex - segment - shift).clamp(0, rest.length - 1) + offset).clamp(
        0,
        last,
      );

  final maneuvers = <NavigationManeuver>[
    if (connector)
      NavigationManeuver(
        type: 1,
        instruction: '直线步行约 ${connectorMeters.round()} 米至道路',
        distanceKm: connectorMeters / 1000,
        beginShapeIndex: 0,
        endShapeIndex: 1,
      ),
  ];
  for (final maneuver in leg.maneuvers) {
    final arrival = _arrivalManeuverTypes.contains(maneuver.type);
    if (maneuver.endShapeIndex <= segment && !arrival) continue;
    final begin = toShape(maneuver.beginShapeIndex);
    final end = math.max(begin, toShape(maneuver.endShapeIndex));
    // A maneuver started before the join point (or a turn right at it,
    // reached by the connector) is relative to the cached route's own
    // approach, not to where the walker comes from.
    final begunBefore =
        maneuver.beginShapeIndex < segment ||
        (maneuver.beginShapeIndex == segment && point != legShape[segment]);
    final turnAtJoin =
        connector &&
        maneuver.type != 1 &&
        toShape(maneuver.beginShapeIndex) == offset;
    final cut = !arrival && (begunBefore || turnAtJoin);
    maneuvers.add(
      NavigationManeuver(
        type: cut ? _continueManeuverType : maneuver.type,
        instruction: cut ? '沿道路继续前行' : maneuver.instruction,
        distanceKm: cut
            ? _pathMeters(shape.sublist(begin, end + 1)) / 1000
            : maneuver.distanceKm,
        beginShapeIndex: begin,
        endShapeIndex: end,
      ),
    );
  }
  if (!maneuvers.any(
    (maneuver) => _arrivalManeuverTypes.contains(maneuver.type),
  )) {
    maneuvers.add(
      NavigationManeuver(
        type: 4,
        instruction: '到达终点',
        distanceKm: 0,
        beginShapeIndex: last,
        endShapeIndex: last,
      ),
    );
  }
  final meters = _pathMeters(shape);
  return (
    shape: shape,
    maneuvers: maneuvers,
    distanceKm: meters / 1000,
    duration: Duration(seconds: (meters / _walkingMetersPerSecond).round()),
  );
}

/// The point of segment [a]–[b] closest to [p] (flat approximation, fine
/// for the short segments of a walking path).
LatLng _closestOnSegment(LatLng p, LatLng a, LatLng b) {
  final scale = math.cos(a.latitude * math.pi / 180);
  final dx = (b.longitude - a.longitude) * scale;
  final dy = b.latitude - a.latitude;
  final lengthSquared = dx * dx + dy * dy;
  if (lengthSquared == 0) return a;
  final t =
      (((p.longitude - a.longitude) * scale) * dx +
          (p.latitude - a.latitude) * dy) /
      lengthSquared;
  if (t <= 0) return a;
  if (t >= 1) return b;
  return LatLng(
    a.latitude + (b.latitude - a.latitude) * t,
    a.longitude + (b.longitude - a.longitude) * t,
  );
}

double _pathMeters(List<LatLng> path) {
  const distance = Distance();
  var meters = 0.0;
  for (var index = 1; index < path.length; index += 1) {
    meters += distance.as(LengthUnit.Meter, path[index - 1], path[index]);
  }
  return meters;
}
