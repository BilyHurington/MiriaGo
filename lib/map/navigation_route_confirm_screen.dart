import 'dart:async';

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';

import '../app_theme.dart';
import '../plan/pilgrimage_models.dart';
import '../plan/pilgrimage_plan_controller.dart';
import '../plan/plan_group_utils.dart';
import '../widgets/app_back_button.dart';
import '../widgets/responsive_button.dart';
import 'current_location_resolver.dart';
import 'in_app_navigation_screen.dart';
import 'map_navigation_launcher.dart';
import 'map_tile_config.dart';
import 'route_leg_cache.dart';
import 'valhalla_route_client.dart';

const _endRouteRed = Color(0xFFFF3B30);

typedef NavigationLocationResolver = Future<LatLng> Function();

class NavigationRouteConfirmScreen extends StatefulWidget {
  const NavigationRouteConfirmScreen({
    required this.point,
    required this.settings,
    this.groupName,
    this.stops = const [],
    this.planController,
    this.routeClient,
    this.locationResolver,
    this.externalNavigationLauncher = const MapNavigationLauncher(),
    this.routeLegCache,
    super.key,
  });

  final PilgrimagePoint point;
  final AppSettings settings;
  final String? groupName;
  final List<PilgrimagePoint> stops;
  final PilgrimagePlanController? planController;
  final ValhallaRouteClient? routeClient;
  final NavigationLocationResolver? locationResolver;
  final MapNavigationLauncher externalNavigationLauncher;

  /// Cached walking legs used when the routing service cannot be reached.
  final RouteLegCache? routeLegCache;

  static Route<void> route({
    required PilgrimagePoint point,
    required AppSettings settings,
    String? groupName,
    List<PilgrimagePoint> stops = const [],
    PilgrimagePlanController? planController,
    ValhallaRouteClient? routeClient,
    NavigationLocationResolver? locationResolver,
    MapNavigationLauncher externalNavigationLauncher =
        const MapNavigationLauncher(),
    RouteLegCache? routeLegCache,
  }) {
    return MaterialPageRoute<void>(
      fullscreenDialog: true,
      builder: (_) => NavigationRouteConfirmScreen(
        point: point,
        settings: settings,
        groupName: groupName,
        stops: stops,
        planController: planController,
        routeClient: routeClient,
        locationResolver: locationResolver,
        externalNavigationLauncher: externalNavigationLauncher,
        routeLegCache: routeLegCache,
      ),
    );
  }

  static Future<void> open(
    BuildContext context, {
    required PilgrimagePoint point,
    required AppSettings settings,
    String? groupName,
    List<PilgrimagePoint> stops = const [],
    PilgrimagePlanController? planController,
    ValhallaRouteClient? routeClient,
    NavigationLocationResolver? locationResolver,
    MapNavigationLauncher externalNavigationLauncher =
        const MapNavigationLauncher(),
    RouteLegCache? routeLegCache,
  }) {
    return Navigator.of(context).push<void>(
      route(
        point: point,
        settings: settings,
        groupName: groupName,
        stops: stops,
        planController: planController,
        routeClient: routeClient,
        locationResolver: locationResolver,
        externalNavigationLauncher: externalNavigationLauncher,
        routeLegCache: routeLegCache,
      ),
    );
  }

  static Future<void> openForPoint(
    BuildContext context, {
    required PilgrimagePoint point,
    required AppSettings settings,
    List<PlanGroupBucket> buckets = const [],
    PilgrimagePlanController? planController,
  }) {
    final tour = inAppNavigationTourFor(point: point, buckets: buckets);
    return open(
      context,
      point: point,
      settings: settings,
      groupName: tour.groupName,
      stops: tour.stops,
      planController: planController,
    );
  }

  @override
  State<NavigationRouteConfirmScreen> createState() =>
      _NavigationRouteConfirmScreenState();
}

class _NavigationRouteConfirmScreenState
    extends State<NavigationRouteConfirmScreen> {
  late final ValhallaRouteClient _routeClient =
      widget.routeClient ?? ValhallaRouteClient();
  NavigationRoute? _route;
  LatLng? _start;
  Object? _error;

  /// The route was built from cached legs (no routing service).
  var _offline = false;

  /// The service could not be reached and no cached route covers the stops.
  var _offlineUnavailable = false;
  var _loading = true;
  var _requestToken = 0;
  final _disposed = Completer<void>();

  late final List<PilgrimagePoint> _resolvedStops = _coordinateStops(
    point: widget.point,
    stops: widget.stops,
  );
  late final List<PilgrimagePoint> _remainingStops = remainingNavigationStops(
    point: widget.point,
    stops: _resolvedStops,
  );

  @override
  void initState() {
    super.initState();
    _loadRoute(_remainingStops);
  }

  @override
  void dispose() {
    // Stops a pending location lookup so it cannot prompt or keep GPS running
    // after the user left, and prevents the route request that would follow.
    if (!_disposed.isCompleted) _disposed.complete();
    super.dispose();
  }

  Future<void> _loadRoute(List<PilgrimagePoint> stops) async {
    final requestToken = ++_requestToken;
    setState(() {
      _loading = true;
      _error = null;
      _offline = false;
      _offlineUnavailable = false;
    });
    LatLng? start;
    try {
      start = _start ?? await _resolveLocation();
      if (!mounted || requestToken != _requestToken) return;
      final route = await _routeClient.route(
        baseUrl: widget.settings.valhallaBaseUrl,
        locations: [start, for (final stop in stops) stop.position],
      );
      if (!mounted || requestToken != _requestToken) return;
      setState(() {
        _start = start;
        _route = route;
        _loading = false;
      });
    } on CurrentLocationCancelled {
      return;
    } on Object catch (error) {
      if (!mounted || requestToken != _requestToken) return;
      // The routing service cannot be reached: walk the cached legs.
      final offline =
          start != null && error is ValhallaRouteException && error.unreachable
          ? await _offlineRoute(start, stops)
          : null;
      if (!mounted || requestToken != _requestToken) return;
      setState(() {
        _loading = false;
        if (offline != null) {
          _start = start;
          _route = offline;
          _offline = true;
        } else {
          _error = error;
          _offlineUnavailable =
              error is ValhallaRouteException && error.unreachable;
        }
      });
    }
  }

  Future<NavigationRoute?> _offlineRoute(
    LatLng start,
    List<PilgrimagePoint> stops,
  ) async {
    final cache = widget.routeLegCache ?? RouteLegCache.instance;
    try {
      await cache.ensureLoaded().timeout(const Duration(seconds: 3));
    } on Object {
      return null;
    }
    return offlineRouteFromCache(
      start: start,
      stops: [for (final stop in stops) stop.position],
      cache: cache,
    );
  }

  Future<LatLng> _resolveLocation() async {
    final custom = widget.locationResolver;
    if (custom != null) return custom();
    final position = await resolveCurrentLocation(cancelled: _disposed.future);
    return LatLng(position.latitude, position.longitude);
  }

  String get _errorMessage {
    final error = _error;
    if (error is CurrentLocationException) {
      return currentLocationFailureMessage(error);
    }
    if (error is ValhallaRouteException) {
      return _offlineUnavailable
          ? '${error.message}\n没有可用的离线路线：可提前在计划页的「离线准备」中缓存这个片区。'
          : error.message;
    }
    return '路线加载失败，请检查定位和路径服务设置';
  }

  @override
  Widget build(BuildContext context) {
    final remainingStops = _remainingStops;
    final canChainZone = remainingStops.length >= 2;
    final routePoints =
        _route?.shape ??
        [
          _start,
          for (final stop in remainingStops) stop.position,
        ].whereType<LatLng>().toList(growable: false);
    final brightness = resolvedAppBrightness(
      widget.settings,
      platformBrightness: MediaQuery.platformBrightnessOf(context),
    );
    applyAppColorsFromSettings(
      widget.settings,
      platformBrightness: MediaQuery.platformBrightnessOf(context),
    );

    return Scaffold(
      key: const ValueKey('navigation-route-confirm-screen'),
      backgroundColor: AppColors.background,
      appBar: AppBar(leading: const AppBackButton(), title: const Text('确认路线')),
      body: Column(
        children: [
          Expanded(
            child: _RoutePreviewMap(
              settings: widget.settings,
              dark: brightness == Brightness.dark,
              routePoints: routePoints,
              stops: remainingStops,
            ),
          ),
          Material(
            color: AppColors.surface,
            elevation: 8,
            shadowColor: Colors.black.withValues(alpha: 0.12),
            child: SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (widget.groupName != null &&
                        widget.groupName!.trim().isNotEmpty) ...[
                      _GroupNameRow(name: widget.groupName!.trim()),
                      const SizedBox(height: 12),
                    ],
                    Text(
                      canChainZone ? '串联整个片区' : '导航到选中点',
                      style: TextStyle(
                        color: AppColors.textPrimary,
                        fontSize: 20,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 0,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      canChainZone
                          ? '按顺序连接 ${remainingStops.length} 个点位：${_stopChainLabel(remainingStops)}'
                          : '终点：${widget.point.name}',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: AppColors.textSecondary,
                        fontSize: 14,
                        height: 1.45,
                        fontWeight: FontWeight.w500,
                        letterSpacing: 0,
                      ),
                    ),
                    const SizedBox(height: 12),
                    if (_loading) ...[
                      const LinearProgressIndicator(minHeight: 3),
                      const SizedBox(height: 8),
                      Text(
                        '正在获取当前位置并规划步行路线…',
                        style: TextStyle(color: AppColors.textSecondary),
                      ),
                    ] else if (_error != null) ...[
                      Text(
                        _errorMessage,
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.error,
                        ),
                      ),
                      const SizedBox(height: 10),
                      ResponsiveTwoButtonRow(
                        spacing: 10,
                        stackBelowWidth: 220,
                        first: OutlinedButton(
                          onPressed: () => _loadRoute(remainingStops),
                          child: const ResponsiveButtonContent(
                            icon: LucideIcons.refreshCw,
                            label: '重试',
                            semanticLabel: '重新规划路线',
                          ),
                        ),
                        second: OutlinedButton(
                          key: const ValueKey(
                            'navigation-route-external-fallback',
                          ),
                          onPressed: _openExternalNavigation,
                          child: ResponsiveButtonContent(
                            icon: LucideIcons.externalLink,
                            label: widget.settings.navigationApp.label,
                            shortLabel: '外部导航',
                            semanticLabel:
                                '使用 ${widget.settings.navigationApp.label} 导航',
                          ),
                        ),
                      ),
                    ] else ...[
                      if (_offline) ...[
                        _OfflineRouteNotice(),
                        const SizedBox(height: 10),
                      ],
                      if (canChainZone) ...[
                        _PrimaryZoneButton(
                          onTap: () => _startNavigation(
                            context,
                            chainZone: true,
                            resolvedStops: _resolvedStops,
                          ),
                        ),
                        const SizedBox(height: 10),
                        _SecondaryPointButton(
                          onTap: () => _startNavigation(
                            context,
                            chainZone: false,
                            resolvedStops: _resolvedStops,
                          ),
                        ),
                      ] else
                        _PrimaryZoneButton(
                          singlePoint: true,
                          onTap: () => _startNavigation(
                            context,
                            chainZone: false,
                            resolvedStops: _resolvedStops,
                          ),
                        ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  void _startNavigation(
    BuildContext context, {
    required bool chainZone,
    required List<PilgrimagePoint> resolvedStops,
  }) {
    final selectedStops = chainZone ? resolvedStops : [widget.point];
    final activeStops = remainingNavigationStops(
      point: widget.point,
      stops: selectedStops,
    );
    if (_route == null || (!chainZone && _remainingStops.length > 1)) {
      _loadAndStart(activeStops, chainZone: chainZone);
      return;
    }
    _openNavigation(activeStops, chainZone: chainZone, route: _route!);
  }

  Future<void> _loadAndStart(
    List<PilgrimagePoint> stops, {
    required bool chainZone,
  }) async {
    await _loadRoute(stops);
    if (!mounted || _route == null || _error != null) return;
    _openNavigation(stops, chainZone: chainZone, route: _route!);
  }

  void _openNavigation(
    List<PilgrimagePoint> stops, {
    required bool chainZone,
    required NavigationRoute route,
  }) {
    Navigator.of(context).pushReplacement(
      InAppNavigationScreen.route(
        point: widget.point,
        settings: widget.settings,
        groupName: chainZone ? widget.groupName : null,
        stops: stops,
        planController: widget.planController,
        initialRoute: route,
        initialRouteOffline: _offline,
        initialLocation: _start!,
        routeClient: _routeClient,
        routeLegCache: widget.routeLegCache,
      ),
    );
  }

  Future<void> _openExternalNavigation() async {
    final opened = await widget.externalNavigationLauncher.openWalking(
      widget.point,
      widget.settings.navigationApp,
    );
    if (!opened && mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('无法打开外部地图')));
    }
  }
}

class _PrimaryZoneButton extends StatelessWidget {
  const _PrimaryZoneButton({required this.onTap, this.singlePoint = false});

  final VoidCallback onTap;
  final bool singlePoint;

  @override
  Widget build(BuildContext context) {
    return FilledButton(
      key: ValueKey(
        singlePoint
            ? 'navigation-route-confirm-point'
            : 'navigation-route-confirm-zone',
      ),
      onPressed: onTap,
      style: FilledButton.styleFrom(
        minimumSize: const Size.fromHeight(46),
        padding: const EdgeInsets.symmetric(horizontal: 16),
      ),
      child: ResponsiveButtonContent(
        icon: singlePoint ? LucideIcons.navigation : LucideIcons.route,
        iconSize: 20,
        label: singlePoint ? '开始导航' : '串联整个片区导航',
        shortLabel: '开始导航',
        semanticLabel: singlePoint ? '开始导航' : '串联整个片区导航',
      ),
    );
  }
}

class _SecondaryPointButton extends StatelessWidget {
  const _SecondaryPointButton({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return OutlinedButton(
      key: const ValueKey('navigation-route-confirm-point'),
      onPressed: onTap,
      style: OutlinedButton.styleFrom(
        minimumSize: const Size.fromHeight(46),
        padding: const EdgeInsets.symmetric(horizontal: 16),
      ),
      child: const ResponsiveButtonContent(
        icon: LucideIcons.mapPin,
        iconSize: 20,
        label: '仅导航到选中点',
        shortLabel: '仅导航到点位',
        semanticLabel: '仅导航到选中点',
      ),
    );
  }
}

class _GroupNameRow extends StatelessWidget {
  const _GroupNameRow({required this.name});

  final String name;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          decoration: BoxDecoration(
            color: AppColors.accent.withValues(alpha: 0.08),
            border: Border.all(color: AppColors.accent.withValues(alpha: 0.42)),
            borderRadius: BorderRadius.circular(4),
          ),
          child: Text(
            '片区',
            style: TextStyle(
              color: AppColors.accent,
              fontSize: 11,
              fontWeight: FontWeight.w700,
              height: 1.15,
              letterSpacing: 0,
            ),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: AppColors.textPrimary,
              fontSize: 14,
              letterSpacing: 0,
            ),
          ),
        ),
      ],
    );
  }
}

class _RoutePreviewMap extends StatefulWidget {
  const _RoutePreviewMap({
    required this.settings,
    required this.dark,
    required this.routePoints,
    required this.stops,
  });

  final AppSettings settings;
  final bool dark;
  final List<LatLng> routePoints;
  final List<PilgrimagePoint> stops;

  @override
  State<_RoutePreviewMap> createState() => _RoutePreviewMapState();
}

class _RoutePreviewMapState extends State<_RoutePreviewMap> {
  final _mapController = MapController();
  static const _fitPadding = EdgeInsets.fromLTRB(40, 28, 40, 28);

  @override
  void didUpdateWidget(covariant _RoutePreviewMap oldWidget) {
    super.didUpdateWidget(oldWidget);
    // initialCameraFit only applies once; the route (and the user's start
    // position) usually arrives after the first build.
    if (!_samePoints(oldWidget.routePoints, widget.routePoints) &&
        widget.routePoints.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        try {
          _mapController.fitCamera(
            CameraFit.coordinates(
              coordinates: widget.routePoints,
              padding: _fitPadding,
              maxZoom: 17,
            ),
          );
        } on Object {
          // The map may not be laid out yet; the next update re-fits.
        }
      });
    }
  }

  static bool _samePoints(List<LatLng> a, List<LatLng> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final settings = widget.settings;
    final dark = widget.dark;
    final routePoints = widget.routePoints;
    final stops = widget.stops;
    if (routePoints.isEmpty) {
      return const SizedBox.expand();
    }

    return FlutterMap(
      mapController: _mapController,
      options: MapOptions(
        initialCameraFit: CameraFit.coordinates(
          coordinates: routePoints,
          padding: _fitPadding,
          maxZoom: 17,
        ),
        minZoom: 4,
        maxZoom: settings.mapMaxZoom.toDouble(),
        interactionOptions: const InteractionOptions(
          flags: InteractiveFlag.all,
        ),
      ),
      children: [
        configuredNavigationMapTileLayer(settings, dark: dark),
        PolylineLayer(
          polylines: [
            Polyline(
              points: routePoints,
              color: configuredMapRouteColor(
                settings,
                dark: dark,
              ).withValues(alpha: 0.28),
              strokeWidth: 12,
            ),
            Polyline(
              points: routePoints,
              color: configuredMapRouteColor(settings, dark: dark),
              strokeWidth: 6,
            ),
          ],
        ),
        MarkerLayer(
          markers: [
            for (var i = 0; i < stops.length; i++)
              if (i == stops.length - 1)
                Marker(
                  point: stops[i].position,
                  width: 36,
                  height: 44,
                  alignment: Alignment.bottomCenter,
                  child: const _DestinationPin(),
                )
              else
                Marker(
                  point: stops[i].position,
                  width: 26,
                  height: 26,
                  child: _WaypointDot(index: i + 1),
                ),
          ],
        ),
        configuredMapAttribution(settings),
      ],
    );
  }
}

class _WaypointDot extends StatelessWidget {
  const _WaypointDot({required this.index});

  final int index;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Container(
        width: 22,
        height: 22,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: AppColors.accent,
          shape: BoxShape.circle,
          border: Border.all(color: Colors.white, width: 2),
        ),
        child: Text(
          '$index',
          style: const TextStyle(
            color: Colors.white,
            fontSize: 11,
            fontWeight: FontWeight.w800,
            height: 1,
          ),
        ),
      ),
    );
  }
}

class _DestinationPin extends StatelessWidget {
  const _DestinationPin();

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Container(
        width: 28,
        height: 28,
        decoration: BoxDecoration(
          color: _endRouteRed,
          shape: BoxShape.circle,
          border: Border.all(color: Colors.white, width: 2.5),
        ),
        child: const Icon(LucideIcons.mapPin, color: Colors.white, size: 16),
      ),
    );
  }
}

List<PilgrimagePoint> _coordinateStops({
  required PilgrimagePoint point,
  required List<PilgrimagePoint> stops,
}) {
  final resolved = [
    for (final stop in stops)
      if (stop.hasCoordinate) stop,
  ];
  if (resolved.isEmpty && point.hasCoordinate) {
    return [point];
  }
  return resolved;
}

String _stopChainLabel(List<PilgrimagePoint> stops) {
  return [for (final stop in stops) stop.name].join(' → ');
}

class _OfflineRouteNotice extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    return Row(
      key: const ValueKey('navigation-offline-route'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(LucideIcons.wifiOff, size: 16, color: AppColors.textSecondary),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            '无法连接路线服务，已改用缓存的离线路线；走到道路前的一段按直线显示。',
            style: TextStyle(
              color: AppColors.textSecondary,
              fontSize: 13,
              height: 1.4,
              letterSpacing: 0,
            ),
          ),
        ),
      ],
    );
  }
}
