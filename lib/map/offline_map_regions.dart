import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:latlong2/latlong.dart';
import 'package:maplibre/maplibre.dart' as ml;

import '../plan/pilgrimage_models.dart';
import 'map_tile_config.dart';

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
  });

  final int regionId;
  final String planId;
  final String groupId;

  /// [OfflineMapBounds.signature] of the box downloaded.
  final String signature;
  final String styleUrl;
  final DateTime? downloadedAt;

  static const _app = 'miriago';

  static Map<String, Object?> metadata({
    required String planId,
    required String groupId,
    required String signature,
    required DateTime downloadedAt,
  }) => {
    'app': _app,
    'planId': planId,
    'groupId': groupId,
    'signature': signature,
    'downloadedAt': downloadedAt.toUtc().toIso8601String(),
  };

  /// Null for regions this app did not create as a group map.
  static OfflineGroupMap? fromRegion({
    required int id,
    required String styleUrl,
    required Map<String, Object?> metadata,
  }) {
    if (metadata['app'] != _app) return null;
    final planId = metadata['planId'];
    final groupId = metadata['groupId'];
    final signature = metadata['signature'];
    if (planId is! String || groupId is! String || signature is! String) {
      return null;
    }
    final downloadedAt = metadata['downloadedAt'];
    return OfflineGroupMap(
      regionId: id,
      planId: planId,
      groupId: groupId,
      signature: signature,
      styleUrl: styleUrl,
      downloadedAt: downloadedAt is String
          ? DateTime.tryParse(downloadedAt)
          : null,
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
  });

  final int loadedTiles;
  final int totalTiles;
  final int loadedBytes;
  final bool done;
  final int? regionId;

  double get fraction =>
      totalTiles == 0 ? 0 : (loadedTiles / totalTiles).clamp(0.0, 1.0);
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
  Future<void> delete(int regionId);
}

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
    return [
      for (final region in regions)
        ?OfflineGroupMap.fromRegion(
          id: region.id,
          styleUrl: region.styleUrl,
          metadata: region.metadata,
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
    // Large enough for any group accepted by [offlineMapMaxTiles], on top
    // of the groups already stored.
    manager.setOfflineTileCountLimit(amount: 100000);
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
          ),
        );
  }

  @override
  Future<void> delete(int regionId) async {
    if (!isSupported) return;
    await (await _offline).deleteRegion(regionId: regionId);
  }
}
