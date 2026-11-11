import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';
import 'package:maplibre/maplibre.dart' as ml;

import '../plan/pilgrimage_models.dart';
import 'localized_map_style.dart';
import 'map_tile_config.dart';
import 'offline_map_registry_stub.dart'
    if (dart.library.io) 'offline_map_registry_io.dart'
    as registry;

/// Zoom levels downloaded for a group. OpenFreeMap's vector tiles stop at
/// 14 and are drawn magnified beyond it, so 14 already has every street;
/// 10 and up keeps the surroundings when zooming out.
const offlineMapMinZoom = 10.0;
const offlineMapMaxZoom = 14.0;

/// Margin around a group's points, for walking to and between them.
const offlineMapPaddingMeters = 500.0;

/// Groups needing more tiles are refused (spread over a whole region).
const offlineMapMaxTiles = 3000;

/// Rough average size of an OpenFreeMap vector tile, for the estimate.
const offlineMapEstimatedBytesPerTile = 60 * 1024;

/// The tile URL template OpenFreeMap currently serves, or null when it
/// cannot be read (offline).
///
/// The template carries the weekly data version. Downloaded tiles are
/// stored under the template of their day; once the map refreshes the
/// TileJSON online, an older download is no longer found, so a group map
/// with another template needs downloading again.
Future<String?> fetchOpenFreeMapTileTemplate() async {
  try {
    final response = await http
        .get(
          Uri.parse(openFreeMapTileJsonUrl),
          headers: const {'Accept': 'application/json'},
        )
        .timeout(const Duration(seconds: 4));
    if (response.statusCode != 200) return null;
    final tiles = (jsonDecode(response.body) as Map)['tiles'];
    return tiles is List && tiles.isNotEmpty && tiles.first is String
        ? tiles.first as String
        : null;
  } on Object {
    return null;
  }
}

/// The style downloaded for offline use, or null when the configured map
/// cannot be stored: only OpenFreeMap styles are known to allow it.
String? offlineMapStyleUrl(AppSettings settings) =>
    settings.mapTileProvider == MapTileProvider.openFreeMap
    ? openFreeMapStyleOption(settings.openFreeMapStyle).styleUrl
    : null;

/// A south-west / north-east box in degrees.
@immutable
class OfflineMapBounds {
  const OfflineMapBounds({
    required this.south,
    required this.west,
    required this.north,
    required this.east,
  });

  final double south;
  final double west;
  final double north;
  final double east;

  /// Rounded to about 10 m, so tiny edits do not ask for a new download.
  String get signature => [
    south,
    west,
    north,
    east,
  ].map((value) => value.toStringAsFixed(4)).join(',');

  ml.LngLatBounds toMapLibre() => ml.LngLatBounds(
    longitudeWest: west,
    longitudeEast: east,
    latitudeSouth: south,
    latitudeNorth: north,
  );
}

/// The box around [points] plus [paddingMeters]; null without points.
OfflineMapBounds? offlineMapBoundsFor(
  Iterable<LatLng> points, {
  double paddingMeters = offlineMapPaddingMeters,
}) {
  final list = points.toList(growable: false);
  if (list.isEmpty) return null;
  var south = list.first.latitude;
  var north = south;
  var west = list.first.longitude;
  var east = west;
  for (final point in list.skip(1)) {
    south = math.min(south, point.latitude);
    north = math.max(north, point.latitude);
    west = math.min(west, point.longitude);
    east = math.max(east, point.longitude);
  }
  const metersPerDegree = 111320.0;
  final latPad = paddingMeters / metersPerDegree;
  final middle = (south + north) / 2 * math.pi / 180;
  final lngPad =
      paddingMeters / (metersPerDegree * math.max(math.cos(middle), 0.01));
  return OfflineMapBounds(
    south: math.max(south - latPad, -85),
    west: math.max(west - lngPad, -180),
    north: math.min(north + latPad, 85),
    east: math.min(east + lngPad, 180),
  );
}

/// Tiles covering [bounds] from [minZoom] to [maxZoom].
int offlineMapTileCount(
  OfflineMapBounds bounds, {
  double minZoom = offlineMapMinZoom,
  double maxZoom = offlineMapMaxZoom,
}) {
  var count = 0;
  for (var zoom = minZoom.floor(); zoom <= maxZoom.floor(); zoom += 1) {
    final n = 1 << zoom;
    int x(double lng) => ((lng + 180) / 360 * n).floor().clamp(0, n - 1);
    int y(double lat) {
      final rad = lat * math.pi / 180;
      final value =
          (1 - math.log(math.tan(rad) + 1 / math.cos(rad)) / math.pi) / 2 * n;
      return value.floor().clamp(0, n - 1);
    }

    final columns = x(bounds.east) - x(bounds.west) + 1;
    final rows = y(bounds.south) - y(bounds.north) + 1;
    count += columns * rows;
  }
  return count;
}

/// A downloaded group map, from the offline database.
@immutable
class OfflineGroupMap {
  const OfflineGroupMap({
    required this.regionId,
    required this.planId,
    required this.groupId,
    required this.signature,
    required this.styleUrl,
    this.downloadedAt,
    this.tileTemplate,
    this.complete = false,
    this.attempt,
  });

  final int regionId;
  final String planId;
  final String groupId;

  /// [OfflineMapBounds.signature] of the box downloaded.
  final String signature;
  final String styleUrl;
  final DateTime? downloadedAt;

  /// [fetchOpenFreeMapTileTemplate] when downloaded, if known.
  final String? tileTemplate;

  /// The download finished (regions are listed from the moment they are
  /// created).
  final bool complete;

  /// Identifies the download attempt that created the region.
  final String? attempt;

  static const _app = 'miriago';

  static Map<String, Object?> metadata({
    required String planId,
    required String groupId,
    required String signature,
    required DateTime downloadedAt,
    String? tileTemplate,
    String? attempt,
  }) => {
    'app': _app,
    'planId': planId,
    'groupId': groupId,
    'signature': signature,
    'downloadedAt': downloadedAt.toUtc().toIso8601String(),
    'tileTemplate': ?tileTemplate,
    'attempt': ?attempt,
  };

  /// Null for regions this app did not create as a group map.
  static OfflineGroupMap? fromRegion({
    required int id,
    required String styleUrl,
    required Map<String, Object?> metadata,
    bool complete = false,
  }) {
    if (metadata['app'] != _app) return null;
    final planId = metadata['planId'];
    final groupId = metadata['groupId'];
    final signature = metadata['signature'];
    if (planId is! String || groupId is! String || signature is! String) {
      return null;
    }
    final downloadedAt = metadata['downloadedAt'];
    final tileTemplate = metadata['tileTemplate'];
    final attempt = metadata['attempt'];
    return OfflineGroupMap(
      regionId: id,
      planId: planId,
      groupId: groupId,
      signature: signature,
      styleUrl: styleUrl,
      downloadedAt: downloadedAt is String
          ? DateTime.tryParse(downloadedAt)
          : null,
      tileTemplate: tileTemplate is String ? tileTemplate : null,
      complete: complete,
      attempt: attempt is String ? attempt : null,
    );
  }
}

/// Download progress of a group map.
@immutable
class OfflineMapProgress {
  const OfflineMapProgress({
    required this.loadedTiles,
    required this.totalTiles,
    required this.loadedBytes,
    required this.done,
    this.regionId,
    this.precise = true,
  });

  final int loadedTiles;
  final int totalTiles;
  final int loadedBytes;
  final bool done;
  final int? regionId;

  /// [totalTiles] is final; early on it is only a lower bound.
  final bool precise;

  /// Null while the total is not known yet.
  double? get fraction => done
      ? 1
      : !precise || totalTiles == 0
      ? null
      : (loadedTiles / totalTiles).clamp(0.0, 1.0);
}

/// The phone's offline map database; replaced in tests.
abstract interface class OfflineMapStore {
  bool get isSupported;
  Future<List<OfflineGroupMap>> groupMaps();
  Stream<OfflineMapProgress> download({
    required String styleUrl,
    required OfflineMapBounds bounds,
    required double pixelDensity,
    required Map<String, Object?> metadata,
  });

  /// Records that [regionId] finished downloading, with the OpenFreeMap
  /// tile template it was downloaded with, if known.
  Future<void> markComplete(int regionId, {String? tileTemplate});
  Future<void> delete(int regionId);
}

/// The OpenFreeMap tile template of the latest finished group map, for
/// drawing the map from the downloaded tiles without a connection.
Future<String?> offlineMapTileTemplate() async =>
    (await registry.readOfflineMapRegistry()).tileTemplate;

/// [OfflineMapStore] on MapLibre's offline database (iOS and Android only).
class MapLibreOfflineMapStore implements OfflineMapStore {
  MapLibreOfflineMapStore._();

  static final instance = MapLibreOfflineMapStore._();

  Future<ml.OfflineManager>? _manager;

  Future<ml.OfflineManager> get _offline =>
      _manager ??= ml.OfflineManager.createInstance();

  @override
  bool get isSupported {
    if (kIsWeb) return false;
    try {
      return ml.OfflineManager.isSupported;
    } on Object {
      return false;
    }
  }

  @override
  Future<List<OfflineGroupMap>> groupMaps() async {
    if (!isSupported) return const [];
    final regions = await (await _offline).listOfflineRegions();
    final completed = (await _registry()).completed;
    return [
      for (final region in regions)
        ?OfflineGroupMap.fromRegion(
          id: region.id,
          styleUrl: region.styleUrl,
          metadata: region.metadata,
          complete: completed.contains(region.id),
        ),
    ];
  }

  @override
  Stream<OfflineMapProgress> download({
    required String styleUrl,
    required OfflineMapBounds bounds,
    required double pixelDensity,
    required Map<String, Object?> metadata,
  }) async* {
    final manager = await _offline;
    // MapLibre's tile count limit only applies to mapbox:// tiles; the
    // size of a group is limited by [offlineMapMaxTiles].
    yield* manager
        .downloadRegion(
          mapStyleUrl: styleUrl,
          bounds: bounds.toMapLibre(),
          minZoom: offlineMapMinZoom,
          maxZoom: offlineMapMaxZoom,
          pixelDensity: pixelDensity,
          metadata: metadata,
        )
        .map(
          (progress) => OfflineMapProgress(
            loadedTiles: progress.loadedTiles,
            totalTiles: progress.totalTiles,
            loadedBytes: progress.loadedBytes,
            done: progress.downloadCompleted,
            regionId: progress.region.id,
            precise: !progress.totalTilesEstimated,
          ),
        );
  }

  @override
  Future<void> markComplete(int regionId, {String? tileTemplate}) =>
      _updateRegistry(
        (current) => (
          completed: {...current.completed, regionId},
          tileTemplate: tileTemplate ?? current.tileTemplate,
        ),
      );

  @override
  Future<void> delete(int regionId) async {
    if (!isSupported) return;
    // Unrecorded first: a stale id could later match a new region.
    await _updateRegistry(
      (current) => (
        completed: {...current.completed}..remove(regionId),
        tileTemplate: current.tileTemplate,
      ),
    );
    await (await _offline).deleteRegion(regionId: regionId);
  }

  /// Registry reads and writes run one at a time.
  static Future<void> _registryQueue = Future.value();

  static Future<registry.OfflineMapRegistry> _registry() {
    final read = _registryQueue.then((_) => registry.readOfflineMapRegistry());
    _registryQueue = read.then((_) {}, onError: (Object _) {});
    return read;
  }

  static Future<void> _updateRegistry(
    registry.OfflineMapRegistry Function(registry.OfflineMapRegistry) change,
  ) {
    final write = _registryQueue.then((_) async {
      final current = await registry.readOfflineMapRegistry();
      await registry.writeOfflineMapRegistry(change(current));
    });
    _registryQueue = write.then((_) {}, onError: (Object _) {});
    return write;
  }
}
