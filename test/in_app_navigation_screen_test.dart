import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:miriago/app_theme.dart';
import 'package:miriago/map/in_app_navigation_screen.dart';
import 'package:miriago/map/route_leg_cache.dart';
import 'package:miriago/map/valhalla_route_client.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:miriago/plan/pilgrimage_models.dart';

void main() {
  const work = PilgrimageWork(
    id: 'work-1',
    title: '测试作品',
    subtitle: '',
    city: '京都',
    source: WorkSource.manual,
  );
  const point = PilgrimagePoint(
    id: 'point-1',
    work: work,
    name: '宇治桥',
    subtitle: '表参道',
    position: LatLng(34.8894, 135.8074),
    episodeLabel: 'EP 1',
    referenceLabel: '手动',
  );

  Future<void> pumpScreen(
    WidgetTester tester, {
    AppSettings settings = const AppSettings(),
    String? groupName,
    List<PilgrimagePoint> stops = const [],
    PilgrimagePoint? startPoint,
    Stream<NavigationLocationSample>? locationStream,
    Stream<double?>? headingStream,
    ValhallaRouteClient? routeClient,
    NavigationPreciseLocationCheck? preciseLocationCheck,
    NavigationRoute? route,
    LatLng? initialLocation,
    RouteLegCache? routeLegCache,
    bool initialRouteOffline = false,
  }) async {
    final selected = startPoint ?? point;
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: Builder(
          builder: (context) {
            return Scaffold(
              body: Center(
                child: FilledButton(
                  onPressed: () => InAppNavigationScreen.open(
                    context,
                    headingStreamFactory: headingStream == null
                        ? null
                        : (_) => headingStream,
                    point: selected,
                    routeClient: routeClient,
                    routeLegCache: routeLegCache,
                    initialRouteOffline: initialRouteOffline,
                    settings: settings,
                    initialRoute: route ?? _testRoute(selected, stops),
                    initialLocation: initialLocation ?? _testStart(selected),
                    preciseLocationCheck: preciseLocationCheck,
                    locationStreamFactory: () =>
                        locationStream ?? const Stream.empty(),
                    groupName: groupName,
                    stops: stops,
                  ),
                  child: const Text('打开导航'),
                ),
              ),
            );
          },
        ),
      ),
    );
    await tester.tap(find.text('打开导航'));
    await tester.pumpAndSettle();
  }

  testWidgets('invalid samples cannot keep an old navigation fix fresh', (
    tester,
  ) async {
    final stream = StreamController<NavigationLocationSample>.broadcast();
    await pumpScreen(tester, locationStream: stream.stream);
    stream.add(
      const NavigationLocationSample(position: LatLng(34.887, 135.805)),
    );
    await tester.pumpAndSettle();
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(seconds: 10));
      stream.add(
        const NavigationLocationSample(position: LatLng(double.nan, 135)),
      );
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(find.textContaining('当前位置可能已过期'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await stream.close();
  });

  testWidgets(
    'navigation remains live when ordinary refresh is off and preserves zoom',
    (tester) async {
      final positions = StreamController<NavigationLocationSample>.broadcast();
      final headings = StreamController<double?>.broadcast();
      await pumpScreen(
        tester,
        settings: const AppSettings(continuousMapLocation: false),
        locationStream: positions.stream,
        headingStream: headings.stream,
      );
      final map = tester
          .widget<FlutterMap>(find.byType(FlutterMap))
          .mapController!;
      map.move(const LatLng(34.886, 135.804), 19);
      headings.add(90);
      positions.add(
        const NavigationLocationSample(position: LatLng(34.887, 135.805)),
      );
      await tester.pumpAndSettle();
      expect(map.camera.center, const LatLng(34.887, 135.805));
      expect(map.camera.zoom, 19);
      expect(
        find.byKey(const ValueKey('navigation-heading-sector')),
        findsOneWidget,
      );
      positions.addError(StateError('service unavailable'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('navigation-location-retry')),
        findsOneWidget,
      );
      positions.add(
        const NavigationLocationSample(position: LatLng(34.8871, 135.8051)),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('navigation-location-retry')),
        findsNothing,
      );
      await tester.pumpWidget(const SizedBox());
      await positions.close();
      await headings.close();
    },
  );

  for (final zoomCase in [(22, 19.0), (22, 14.0), (16, 14.0)]) {
    testWidgets(
      'recenter restores default zoom from ${zoomCase.$2} within max ${zoomCase.$1}',
      (tester) async {
        final positions =
            StreamController<NavigationLocationSample>.broadcast();
        await pumpScreen(
          tester,
          settings: AppSettings(mapMaxZoom: zoomCase.$1),
          locationStream: positions.stream,
        );
        final mapWidget = tester.widget<FlutterMap>(find.byType(FlutterMap));
        final map = mapWidget.mapController!;
        const movedCenter = LatLng(34.886, 135.804);
        const location = LatLng(34.887, 135.805);
        map.move(movedCenter, zoomCase.$2);
        mapWidget.options.onPositionChanged!(map.camera, true);
        positions.add(const NavigationLocationSample(position: location));
        await tester.pumpAndSettle();
        expect(map.camera.center, movedCenter);
        tester
            .widget<InkWell>(
              find.byKey(const ValueKey('in-app-navigation-recenter')),
            )
            .onTap!();
        await tester.pumpAndSettle();
        expect(map.camera.center, location);
        final expectedZoom = zoomCase.$1 < 17 ? 16.0 : 17.0;
        expect(map.camera.zoom, expectedZoom);
        const nextLocation = LatLng(34.8871, 135.8051);
        positions.add(const NavigationLocationSample(position: nextLocation));
        await tester.pumpAndSettle();
        expect(map.camera.center, nextLocation);
        expect(map.camera.zoom, expectedZoom);
        await tester.pumpWidget(const SizedBox());
        await positions.close();
      },
    );
  }

  testWidgets('renders light-mode apple-style navigation chrome', (
    tester,
  ) async {
    await pumpScreen(tester);

    expect(
      find.byKey(const ValueKey('in-app-navigation-screen')),
      findsOneWidget,
    );
    expect(
      _metersLabelNear(_testStart(point), _testTurn(point)),
      findsOneWidget,
    );
    expect(find.text('右转进入表参道'), findsOneWidget);
    expect(find.textContaining('终点: 宇治桥'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('in-app-navigation-trip-summary')),
      findsOneWidget,
    );
    expect(find.text('到达'), findsOneWidget);
    expect(find.text('小时'), findsOneWidget);
    expect(find.text('公里'), findsOneWidget);
    expect(find.text('17 分钟'), findsNothing);
    expect(
      find.byKey(const ValueKey('in-app-navigation-expand')),
      findsOneWidget,
    );
    expect(find.text('结束路线'), findsNothing);
  });

  testWidgets('navigation chrome uses theme accent instead of map blue', (
    tester,
  ) async {
    await pumpScreen(tester);

    final icon = tester.widget<Icon>(
      find.descendant(
        of: find.byKey(const ValueKey('in-app-navigation-recenter')),
        matching: find.byType(Icon),
      ),
    );
    expect(icon.color, AppColors.accent);
    expect(icon.color, isNot(const Color(0xFF007AFF)));
  });

  testWidgets(
    'collapsing the bottom panel keeps the sheet flush with the screen',
    (tester) async {
      await pumpScreen(tester);

      await tester.tap(find.byKey(const ValueKey('in-app-navigation-expand')));
      await tester.pumpAndSettle();

      await tester.tap(
        find.byKey(const ValueKey('in-app-navigation-collapse')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 140));

      final panel = tester.getRect(
        find.byKey(const ValueKey('in-app-navigation-bottom-panel')),
      );
      expect(panel.bottom, 844);
      expect(panel.height, greaterThan(80));
    },
  );

  testWidgets('expanded sheet shows destination details and can end route', (
    tester,
  ) async {
    await pumpScreen(tester);

    await tester.tap(find.byKey(const ValueKey('in-app-navigation-expand')));
    await tester.pumpAndSettle();

    expect(find.text('结束路线'), findsOneWidget);
    expect(find.text('已到达'), findsOneWidget);
    expect(find.text('全部点位'), findsOneWidget);
    expect(find.text('到达'), findsOneWidget);
    expect(find.text('小时'), findsOneWidget);
    expect(find.text('公里'), findsOneWidget);
    expect(find.text('详细信息'), findsNothing);
    expect(find.text('宇治桥'), findsWidgets);
    expect(find.textContaining('测试作品'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('in-app-navigation-collapse')),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const ValueKey('in-app-navigation-all-stops')));
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey('in-app-navigation-all-stops-sheet')),
      findsOneWidget,
    );
    expect(find.textContaining('终点: 宇治桥'), findsWidgets);

    Navigator.of(
      tester.element(
        find.byKey(const ValueKey('in-app-navigation-all-stops-sheet')),
      ),
    ).pop();
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('in-app-navigation-end-route')));
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey('in-app-navigation-screen')),
      findsNothing,
    );
  });

  testWidgets('map attribution stays above the warnings and panel', (
    tester,
  ) async {
    await pumpScreen(
      tester,
      preciseLocationCheck: ({required mayRequest}) async => false,
    );
    await tester.pumpAndSettle();
    final warning = find.byKey(
      const ValueKey('navigation-precise-location-warning'),
    );
    expect(warning, findsOneWidget);
    final attribution = find.byType(RichAttributionWidget);
    expect(attribution, findsOneWidget);
    final button = find.descendant(
      of: attribution,
      matching: find.byType(IconButton),
    );
    expect(
      tester.getRect(button.first).bottom,
      lessThanOrEqualTo(tester.getRect(warning).top),
    );

    await tester.tap(find.byKey(const ValueKey('in-app-navigation-expand')));
    await tester.pumpAndSettle();
    expect(
      tester.getRect(button.first).bottom,
      lessThanOrEqualTo(tester.getRect(warning).top),
    );
  });

  testWidgets('expanded sheet can mark arrival manually', (tester) async {
    const lastPoint = PilgrimagePoint(
      id: 'point-2',
      work: work,
      name: '京阪宇治站前',
      subtitle: '京阪宇治駅前',
      position: LatLng(34.8942, 135.8069),
      episodeLabel: 'EP 5',
      referenceLabel: '手动',
    );
    await pumpScreen(tester, stops: const [point, lastPoint]);

    await tester.tap(find.byKey(const ValueKey('in-app-navigation-expand')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('in-app-navigation-arrive')));
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey('in-app-navigation-arrival-sheet')),
      findsOneWidget,
    );
    expect(find.text('打开相机'), findsOneWidget);
    expect(find.text('前往下一点'), findsOneWidget);
  });

  testWidgets(
    'manual and queued automatic arrival share one sheet and advance once',
    (tester) async {
      final next = point.copyWith(
        id: 'next',
        name: 'Next stop',
        position: const LatLng(34.9, 135.82),
      );
      final positions = StreamController<NavigationLocationSample>.broadcast(
        sync: true,
      );
      final routes = _RecordingRouteClient();
      await pumpScreen(
        tester,
        stops: [point, next],
        locationStream: positions.stream,
        routeClient: routes,
      );
      await tester.tap(find.byKey(const ValueKey('in-app-navigation-expand')));
      await tester.pumpAndSettle();
      final arrive = tester
          .widget<OutlinedButton>(
            find.byKey(const ValueKey('in-app-navigation-arrive')),
          )
          .onPressed!;
      positions.add(NavigationLocationSample(position: point.position));
      arrive();
      arrive();
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('in-app-navigation-arrival-sheet')),
        findsOneWidget,
      );
      await tester.tap(find.text('前往下一点'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('in-app-navigation-arrival-sheet')),
        findsNothing,
      );
      expect(routes.requests, hasLength(1));
      expect(routes.requests.single.last, next.position);
      await tester.tap(find.byKey(const ValueKey('in-app-navigation-expand')));
      await tester.pumpAndSettle();
      tester
          .widget<OutlinedButton>(
            find.byKey(const ValueKey('in-app-navigation-arrive')),
          )
          .onPressed!();
      await tester.pumpAndSettle();
      expect(find.text('前往下一点'), findsNothing);
      expect(
        find.byKey(const ValueKey('in-app-navigation-arrival-sheet')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await positions.close();
    },
  );

  testWidgets(
    'rapid target changes bypass throttle and ignore older route responses',
    (tester) async {
      final next = point.copyWith(
        id: 'next',
        position: const LatLng(34.9, 135.82),
      );
      final last = point.copyWith(
        id: 'last',
        position: const LatLng(34.91, 135.83),
      );
      final routes = _DeferredRouteClient();
      await pumpScreen(tester, stops: [point, next, last], routeClient: routes);
      for (var i = 0; i < 2; i++) {
        await tester.tap(
          find.byKey(const ValueKey('in-app-navigation-expand')),
        );
        await tester.pumpAndSettle();
        tester
            .widget<OutlinedButton>(
              find.byKey(const ValueKey('in-app-navigation-arrive')),
            )
            .onPressed!();
        await tester.pumpAndSettle();
        await tester.tap(find.text('前往下一点'));
        await tester.pumpAndSettle();
      }
      expect(routes.requests, hasLength(2));
      expect(routes.requests.last, hasLength(2));
      expect(routes.requests.last.last, last.position);
      NavigationRoute response(int index) => NavigationRoute(
        shape: routes.requests[index],
        maneuvers: const [],
        distanceKm: 1,
        duration: const Duration(minutes: 10),
      );
      routes.responses[1].complete(response(1));
      await tester.pumpAndSettle();
      final latest = tester
          .widget<PolylineLayer>(find.byType(PolylineLayer))
          .polylines
          .first
          .points;
      expect(latest, routes.requests[1]);
      routes.responses[0].complete(response(0));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<PolylineLayer>(find.byType(PolylineLayer))
            .polylines
            .first
            .points,
        latest,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('trip summary stays visible after collapsing the panel', (
    tester,
  ) async {
    await pumpScreen(tester, groupName: '宇治站附近');

    expect(
      find.byKey(const ValueKey('in-app-navigation-trip-summary')),
      findsOneWidget,
    );
    expect(find.text('到达'), findsOneWidget);
    expect(find.textContaining('终点: 宇治桥'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('in-app-navigation-expand')));
    await tester.pumpAndSettle();
    expect(find.text('结束路线'), findsOneWidget);
    expect(find.text('到达'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('in-app-navigation-collapse')));
    await tester.pumpAndSettle();

    expect(find.text('结束路线'), findsNothing);
    expect(
      find.byKey(const ValueKey('in-app-navigation-trip-summary')),
      findsOneWidget,
    );
    expect(find.text('到达'), findsOneWidget);
    expect(find.text('小时'), findsOneWidget);
    expect(find.text('公里'), findsOneWidget);
    expect(find.text('片区'), findsOneWidget);
    expect(find.text('宇治站附近'), findsOneWidget);
    expect(find.textContaining('终点: 宇治桥'), findsOneWidget);
    final zoneStrip = tester.getRect(
      find.byKey(const ValueKey('in-app-navigation-top-zone')),
    );
    expect(zoneStrip.center.dx, closeTo(195, 24));
    expect(zoneStrip.top, lessThan(80));
    expect(zoneStrip.width, greaterThan(300));
  });

  testWidgets('instruction pager can swipe to the next preview step', (
    tester,
  ) async {
    await pumpScreen(tester);

    await tester.drag(
      find.byKey(const ValueKey('in-app-navigation-steps')),
      const Offset(-280, 0),
    );
    await tester.pumpAndSettle();

    expect(find.text('210米'), findsOneWidget);
    expect(find.text('到达终点 宇治桥'), findsOneWidget);
  });

  testWidgets('dark theme mode uses dark navigation chrome', (tester) async {
    await pumpScreen(
      tester,
      settings: const AppSettings(themeMode: AppThemeMode.dark),
    );

    final scaffold = tester.widget<Scaffold>(
      find.byKey(const ValueKey('in-app-navigation-screen')),
    );
    expect(scaffold.backgroundColor, const Color(0xFF1C1C1E));
    expect(find.text('右转进入表参道'), findsOneWidget);
    expect(find.textContaining('终点: 宇治桥'), findsOneWidget);
  });

  test('resolvedAppBrightness follows light, dark, and system', () {
    expect(
      resolvedAppBrightness(
        const AppSettings(),
        platformBrightness: Brightness.dark,
      ),
      Brightness.light,
    );
    expect(
      resolvedAppBrightness(
        const AppSettings(themeMode: AppThemeMode.dark),
        platformBrightness: Brightness.light,
      ),
      Brightness.dark,
    );
    expect(
      resolvedAppBrightness(
        const AppSettings(themeMode: AppThemeMode.system),
        platformBrightness: Brightness.dark,
      ),
      Brightness.dark,
    );
  });

  testWidgets('zone tour shows next stop, group badge, and all points', (
    tester,
  ) async {
    const lastPoint = PilgrimagePoint(
      id: 'point-2',
      work: work,
      name: '京阪宇治站前',
      subtitle: '京阪宇治駅前',
      position: LatLng(34.8942, 135.8069),
      episodeLabel: 'EP 5',
      referenceLabel: '手动',
    );

    await pumpScreen(
      tester,
      groupName: '宇治站附近',
      stops: const [point, lastPoint],
    );

    expect(find.text('片区'), findsOneWidget);
    expect(find.text('宇治站附近'), findsOneWidget);
    expect(find.text('宇治桥'), findsOneWidget);
    expect(find.textContaining('下一个:'), findsNothing);
    expect(find.textContaining('终点: 宇治桥'), findsNothing);

    await tester.tap(find.byKey(const ValueKey('in-app-navigation-expand')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('in-app-navigation-all-stops')));
    await tester.pumpAndSettle();

    expect(find.textContaining('下一个:'), findsNothing);
    expect(find.textContaining('终点: 京阪宇治站前'), findsWidgets);
  });

  testWidgets('live location opens arrival sheet and advances to next stop', (
    tester,
  ) async {
    const lastPoint = PilgrimagePoint(
      id: 'point-2',
      work: work,
      name: '京阪宇治站前',
      subtitle: '京阪宇治駅前',
      position: LatLng(34.8942, 135.8069),
      episodeLabel: 'EP 5',
      referenceLabel: '手动',
    );
    final locations = StreamController<NavigationLocationSample>.broadcast();
    addTearDown(locations.close);
    await pumpScreen(
      tester,
      stops: const [point, lastPoint],
      locationStream: locations.stream,
    );

    locations.add(
      NavigationLocationSample(position: point.position, accuracy: 5),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('in-app-navigation-arrival-sheet')),
      findsOneWidget,
    );
    expect(find.textContaining('第 1 / 2 个剩余点位'), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey('in-app-navigation-arrival-next')),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('终点: 京阪宇治站前'), findsOneWidget);
  });

  testWidgets('without a route service, the next leg comes from the cache', (
    tester,
  ) async {
    final next = point.copyWith(
      id: 'next',
      name: 'Next stop',
      position: const LatLng(34.8910, 135.8090),
    );
    final cache = RouteLegCache(storeOverride: _MemoryRouteLegStore());
    await cache.putAll([
      CachedRouteLeg(
        from: point.position,
        to: next.position,
        shape: [point.position, const LatLng(34.8902, 135.8082), next.position],
        maneuvers: const [
          NavigationManeuver(
            type: 10,
            instruction: '缓存的右转',
            distanceKm: 0.2,
            beginShapeIndex: 0,
            endShapeIndex: 2,
          ),
        ],
        distanceKm: 0.2,
        duration: const Duration(minutes: 3),
        cachedAt: DateTime(2026),
      ),
    ]);
    final positions = StreamController<NavigationLocationSample>.broadcast(
      sync: true,
    );
    await pumpScreen(
      tester,
      stops: [point, next],
      locationStream: positions.stream,
      routeClient: _OfflineRouteClient(),
      routeLegCache: cache,
    );
    expect(
      find.byKey(const ValueKey('in-app-navigation-offline')),
      findsNothing,
    );
    positions.add(NavigationLocationSample(position: point.position));
    await tester.pumpAndSettle();
    await tester.tap(find.text('前往下一点'));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('in-app-navigation-offline')),
      findsOneWidget,
    );
    await tester.pumpWidget(const SizedBox());
    await positions.close();
  });

  testWidgets('an offline route is replaced once the service answers', (
    tester,
  ) async {
    final positions = StreamController<NavigationLocationSample>.broadcast(
      sync: true,
    );
    final routes = _RecordingRouteClient();
    await pumpScreen(
      tester,
      locationStream: positions.stream,
      routeClient: routes,
      initialRouteOffline: true,
    );
    expect(
      find.byKey(const ValueKey('in-app-navigation-offline')),
      findsOneWidget,
    );
    positions.add(NavigationLocationSample(position: _testStart(point)));
    await tester.pumpAndSettle();
    expect(routes.requests, hasLength(1));
    expect(
      find.byKey(const ValueKey('in-app-navigation-offline')),
      findsNothing,
    );
    await tester.pumpWidget(const SizedBox());
    await positions.close();
  });

  testWidgets('zone tour from a later point skips earlier stops', (
    tester,
  ) async {
    const firstPoint = PilgrimagePoint(
      id: 'point-0',
      work: work,
      name: '井用机前步行道',
      subtitle: 'あじろぎの道',
      position: LatLng(34.8899, 135.8081),
      episodeLabel: 'EP 1',
      referenceLabel: '手动',
    );
    const lastPoint = PilgrimagePoint(
      id: 'point-2',
      work: work,
      name: '京阪宇治站前',
      subtitle: '京阪宇治駅前',
      position: LatLng(34.8942, 135.8069),
      episodeLabel: 'EP 5',
      referenceLabel: '手动',
    );

    await pumpScreen(
      tester,
      groupName: '宇治站附近',
      stops: const [firstPoint, point, lastPoint],
    );

    expect(find.textContaining('宇治桥'), findsOneWidget);
    expect(find.textContaining('下一个:'), findsNothing);
    expect(find.textContaining('下一个: 井用机前步行道'), findsNothing);

    await tester.tap(find.byKey(const ValueKey('in-app-navigation-expand')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('in-app-navigation-all-stops')));
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey('in-app-navigation-stop-skipped-point-0')),
      findsOneWidget,
    );
    expect(find.text('井用机前步行道'), findsOneWidget);
    expect(find.textContaining('宇治桥'), findsWidgets);
    expect(find.textContaining('下一个:'), findsNothing);
    expect(find.textContaining('终点: 京阪宇治站前'), findsOneWidget);
  });

  test('maneuver icons follow Valhalla maneuver types', () {
    expect(navigationManeuverIcon(10), LucideIcons.cornerUpRight);
    expect(navigationManeuverIcon(15), LucideIcons.cornerUpLeft);
    expect(navigationManeuverIcon(9), LucideIcons.arrowUpRight);
    expect(navigationManeuverIcon(16), LucideIcons.arrowUpLeft);
    expect(navigationManeuverIcon(8), LucideIcons.arrowUp);
    expect(navigationManeuverIcon(1), LucideIcons.arrowUp);
    for (final arrive in [4, 5, 6]) {
      expect(navigationManeuverIcon(arrive), LucideIcons.flag);
    }
    expect(navigationManeuverIcon(12), LucideIcons.redo2);
    expect(navigationManeuverIcon(13), LucideIcons.undo2);
  });

  testWidgets('banner counts down to the upcoming turn', (tester) async {
    final positions = StreamController<NavigationLocationSample>.broadcast();
    addTearDown(positions.close);
    await pumpScreen(tester, locationStream: positions.stream);
    final start = _testStart(point);
    final turn = _testTurn(point);
    final halfway = LatLng(
      (start.latitude + turn.latitude) / 2,
      (start.longitude + turn.longitude) / 2,
    );
    positions.add(NavigationLocationSample(position: halfway, accuracy: 5));
    await tester.pumpAndSettle();
    expect(find.text('右转进入表参道'), findsOneWidget);
    expect(_metersLabelNear(halfway, turn), findsOneWidget);

    // Past the turn the banner moves on to the arrival maneuver.
    final afterTurn = LatLng(turn.latitude + 0.0005, turn.longitude);
    positions.add(NavigationLocationSample(position: afterTurn, accuracy: 5));
    await tester.pumpAndSettle();
    expect(find.text('到达终点 宇治桥'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('dismissed arrival prompt stays closed until the user leaves', (
    tester,
  ) async {
    const lastPoint = PilgrimagePoint(
      id: 'point-2',
      work: work,
      name: '京阪宇治站前',
      subtitle: '京阪宇治駅前',
      position: LatLng(34.8942, 135.8069),
      episodeLabel: 'EP 5',
      referenceLabel: '手动',
    );
    final positions = StreamController<NavigationLocationSample>.broadcast(
      sync: true,
    );
    addTearDown(positions.close);
    await pumpScreen(
      tester,
      stops: const [point, lastPoint],
      locationStream: positions.stream,
    );
    final sheet = find.byKey(const ValueKey('in-app-navigation-arrival-sheet'));

    positions.add(NavigationLocationSample(position: point.position));
    await tester.pumpAndSettle();
    expect(sheet, findsOneWidget);
    await tester.tapAt(const Offset(20, 20));
    await tester.pumpAndSettle();
    expect(sheet, findsNothing);
    // Location restarts after the sheet closes once the old subscription's
    // cancel future (completed in the root zone) resolves.
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pumpAndSettle();

    for (var i = 0; i < 3; i++) {
      positions.add(NavigationLocationSample(position: point.position));
      await tester.pumpAndSettle();
      expect(sheet, findsNothing);
    }

    // About 110 m away re-arms the prompt; coming back opens it again.
    positions.add(
      NavigationLocationSample(
        position: LatLng(
          point.position.latitude - 0.001,
          point.position.longitude,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(sheet, findsNothing);
    positions.add(NavigationLocationSample(position: point.position));
    await tester.pumpAndSettle();
    expect(sheet, findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('coarse fixes cannot trigger arrival or rerouting', (
    tester,
  ) async {
    final positions = StreamController<NavigationLocationSample>.broadcast();
    addTearDown(positions.close);
    final routes = _RecordingRouteClient();
    await pumpScreen(
      tester,
      locationStream: positions.stream,
      routeClient: routes,
    );
    // Within an unbounded accuracy+8 radius, but the fix is too coarse.
    positions.add(
      NavigationLocationSample(
        position: LatLng(
          point.position.latitude - 0.002,
          point.position.longitude,
        ),
        accuracy: 1500,
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('in-app-navigation-arrival-sheet')),
      findsNothing,
    );
    // Far off route, but coarse: no reroute.
    for (var i = 0; i < 4; i++) {
      positions.add(
        const NavigationLocationSample(
          position: LatLng(34.95, 135.9),
          accuracy: 1500,
        ),
      );
      await tester.pumpAndSettle();
    }
    expect(routes.requests, isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('warns when only approximate location is available', (
    tester,
  ) async {
    await pumpScreen(
      tester,
      preciseLocationCheck: ({required mayRequest}) async => false,
    );
    expect(
      find.byKey(const ValueKey('navigation-precise-location-warning')),
      findsOneWidget,
    );
  });

  testWidgets('no approximate-location warning when precise or unknown', (
    tester,
  ) async {
    await pumpScreen(
      tester,
      preciseLocationCheck: ({required mayRequest}) async => true,
    );
    expect(
      find.byKey(const ValueKey('navigation-precise-location-warning')),
      findsNothing,
    );
  });

  testWidgets(
    'chained route stays on the first leg when start is a later stop',
    (tester) async {
      // Leg 1: start -> turn -> first stop. Leg 2 returns to the start, which
      // is also the second stop. Leg 2 ends exactly on the user; leg 1 starts a
      // few metres away (Valhalla snaps the origin onto the road).
      final userLocation = _testStart(point);
      final snappedStart = LatLng(
        userLocation.latitude + 0.00004,
        userLocation.longitude,
      );
      final turn = _testTurn(point);
      final secondStop = point.copyWith(
        id: 'second',
        name: 'JR 宇治站',
        position: userLocation,
      );
      final route = NavigationRoute(
        shape: [snappedStart, turn, point.position, turn, userLocation],
        maneuvers: const [
          NavigationManeuver(
            type: 1,
            instruction: '开始步行',
            distanceKm: 0.2,
            beginShapeIndex: 0,
            endShapeIndex: 1,
          ),
          NavigationManeuver(
            type: 10,
            instruction: '右转进入表参道',
            distanceKm: 0.3,
            beginShapeIndex: 1,
            endShapeIndex: 2,
          ),
          NavigationManeuver(
            type: 4,
            instruction: '到达第一站',
            distanceKm: 0,
            beginShapeIndex: 2,
            endShapeIndex: 2,
          ),
          NavigationManeuver(
            type: 1,
            instruction: '返回出发',
            distanceKm: 0.3,
            beginShapeIndex: 2,
            endShapeIndex: 3,
          ),
          NavigationManeuver(
            type: 15,
            instruction: '左转返回车站',
            distanceKm: 0.2,
            beginShapeIndex: 3,
            endShapeIndex: 4,
          ),
          NavigationManeuver(
            type: 4,
            instruction: '到达车站',
            distanceKm: 0,
            beginShapeIndex: 4,
            endShapeIndex: 4,
          ),
        ],
        distanceKm: 1,
        duration: const Duration(minutes: 14),
        legs: const [
          NavigationLeg(
            startShapeIndex: 0,
            endShapeIndex: 2,
            firstManeuverIndex: 0,
            maneuverCount: 3,
            distanceKm: 0.5,
            duration: Duration(minutes: 7),
          ),
          NavigationLeg(
            startShapeIndex: 2,
            endShapeIndex: 4,
            firstManeuverIndex: 3,
            maneuverCount: 3,
            distanceKm: 0.5,
            duration: Duration(minutes: 7),
          ),
        ],
      );
      final positions = StreamController<NavigationLocationSample>.broadcast();
      addTearDown(positions.close);
      await pumpScreen(
        tester,
        stops: [point, secondStop],
        route: route,
        initialLocation: userLocation,
        locationStream: positions.stream,
      );
      expect(find.text('右转进入表参道'), findsOneWidget);
      positions.add(
        NavigationLocationSample(position: userLocation, accuracy: 5),
      );
      await tester.pumpAndSettle();
      expect(find.text('右转进入表参道'), findsOneWidget);
      expect(find.text('到达车站'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('long routes show a dot window and a step counter', (
    tester,
  ) async {
    final start = _testStart(point);
    final shape = [
      for (var i = 0; i <= 30; i++)
        LatLng(start.latitude + i * 0.0001, start.longitude),
    ];
    final route = NavigationRoute(
      shape: shape,
      maneuvers: [
        for (var i = 0; i < 30; i++)
          NavigationManeuver(
            type: i.isEven ? 10 : 15,
            instruction: '第${i + 1}步',
            distanceKm: 0.011,
            beginShapeIndex: i,
            endShapeIndex: i + 1,
          ),
      ],
      distanceKm: 0.33,
      duration: const Duration(minutes: 5),
    );
    await pumpScreen(tester, route: route, initialLocation: start);
    final dots = find.byKey(const ValueKey('in-app-navigation-step-dots'));
    expect(dots, findsOneWidget);
    expect(find.textContaining('/ 30'), findsOneWidget);
    expect(
      find.descendant(of: dots, matching: find.byType(Container)),
      findsNWidgets(9),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('intermediate stops are announced as waypoints', (tester) async {
    const lastPoint = PilgrimagePoint(
      id: 'point-2',
      work: work,
      name: '京阪宇治站前',
      subtitle: '京阪宇治駅前',
      position: LatLng(34.8942, 135.8069),
      episodeLabel: 'EP 5',
      referenceLabel: '手动',
    );
    final start = _testStart(point);
    final route = NavigationRoute(
      shape: [start, point.position, lastPoint.position],
      maneuvers: const [
        NavigationManeuver(
          type: 1,
          instruction: '开始步行',
          distanceKm: 0.3,
          beginShapeIndex: 0,
          endShapeIndex: 1,
        ),
        NavigationManeuver(
          type: 5,
          instruction: '到达终点',
          distanceKm: 0,
          beginShapeIndex: 1,
          endShapeIndex: 1,
        ),
        NavigationManeuver(
          type: 1,
          instruction: '开始步行',
          distanceKm: 0.5,
          beginShapeIndex: 1,
          endShapeIndex: 2,
        ),
        NavigationManeuver(
          type: 4,
          instruction: '到达终点',
          distanceKm: 0,
          beginShapeIndex: 2,
          endShapeIndex: 2,
        ),
      ],
      distanceKm: 0.8,
      duration: const Duration(minutes: 11),
      legs: const [
        NavigationLeg(
          startShapeIndex: 0,
          endShapeIndex: 1,
          firstManeuverIndex: 0,
          maneuverCount: 2,
          distanceKm: 0.3,
          duration: Duration(minutes: 4),
        ),
        NavigationLeg(
          startShapeIndex: 1,
          endShapeIndex: 2,
          firstManeuverIndex: 2,
          maneuverCount: 2,
          distanceKm: 0.5,
          duration: Duration(minutes: 7),
        ),
      ],
    );
    await pumpScreen(
      tester,
      stops: const [point, lastPoint],
      route: route,
      initialLocation: start,
    );
    expect(find.text('到达途经点 宇治桥，在右侧'), findsOneWidget);
    expect(find.text('到达终点'), findsNothing);
  });

  testWidgets('reaching the end of the leg counts as arrival', (tester) async {
    // The stop sits ~70 m from the end of the walkable route.
    final routeEnd = LatLng(
      point.position.latitude - 0.0006,
      point.position.longitude,
    );
    final start = _testStart(point);
    final route = NavigationRoute(
      shape: [start, routeEnd],
      maneuvers: const [],
      distanceKm: 0.3,
      duration: const Duration(minutes: 4),
    );
    final positions = StreamController<NavigationLocationSample>.broadcast();
    addTearDown(positions.close);
    await pumpScreen(
      tester,
      route: route,
      initialLocation: start,
      locationStream: positions.stream,
    );
    positions.add(NavigationLocationSample(position: routeEnd, accuracy: 5));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('in-app-navigation-arrival-sheet')),
      findsOneWidget,
    );
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('browsing steps is not overridden by the next location fix', (
    tester,
  ) async {
    final positions = StreamController<NavigationLocationSample>.broadcast();
    addTearDown(positions.close);
    await pumpScreen(tester, locationStream: positions.stream);
    await tester.drag(
      find.byKey(const ValueKey('in-app-navigation-steps')),
      const Offset(-280, 0),
    );
    await tester.pumpAndSettle();
    expect(find.text('到达终点 宇治桥'), findsOneWidget);
    final start = _testStart(point);
    positions.add(
      NavigationLocationSample(
        position: LatLng(start.latitude, start.longitude + 0.0002),
        accuracy: 5,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('到达终点 宇治桥'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}

class _DeferredRouteClient extends ValhallaRouteClient {
  final requests = <List<LatLng>>[];
  final responses = <Completer<NavigationRoute>>[];
  @override
  Future<NavigationRoute> route({
    required String baseUrl,
    required List<LatLng> locations,
  }) {
    requests.add(List.of(locations));
    final response = Completer<NavigationRoute>();
    responses.add(response);
    return response.future;
  }
}

class _RecordingRouteClient extends ValhallaRouteClient {
  final requests = <List<LatLng>>[];

  @override
  Future<NavigationRoute> route({
    required String baseUrl,
    required List<LatLng> locations,
  }) async {
    requests.add(List.of(locations));
    return NavigationRoute(
      shape: locations,
      maneuvers: const [],
      distanceKm: 1,
      duration: const Duration(minutes: 10),
    );
  }
}

NavigationRoute _testRoute(
  PilgrimagePoint selected,
  List<PilgrimagePoint> stops,
) {
  final targets = stops.isEmpty ? [selected] : stops;
  final start = _testStart(selected);
  final shape = [
    start,
    _testTurn(selected),
    for (final point in targets) point.position,
  ];
  return NavigationRoute(
    shape: shape,
    maneuvers: [
      const NavigationManeuver(
        type: 1,
        instruction: '开始步行',
        distanceKm: 0.475,
        beginShapeIndex: 0,
        endShapeIndex: 1,
      ),
      const NavigationManeuver(
        type: 10,
        instruction: '右转进入表参道',
        distanceKm: 0.210,
        beginShapeIndex: 1,
        endShapeIndex: 2,
      ),
      NavigationManeuver(
        type: 4,
        instruction: '到达终点',
        distanceKm: 0,
        beginShapeIndex: shape.length - 1,
        endShapeIndex: shape.length - 1,
      ),
    ],
    distanceKm: 0.685,
    duration: const Duration(minutes: 12),
  );
}

LatLng _testStart(PilgrimagePoint selected) => LatLng(
  selected.position.latitude - 0.003,
  selected.position.longitude - 0.002,
);

LatLng _testTurn(PilgrimagePoint selected) =>
    LatLng(selected.position.latitude - 0.003, selected.position.longitude);

/// Finds a "N米" label within [tolerance] metres of the straight-line distance;
/// the banner measures along the route with a local projection, so it may
/// differ from Vincenty by a metre or two.
Finder _metersLabelNear(LatLng from, LatLng to, {int tolerance = 3}) {
  final expected = const Distance()(from, to).round();
  return find.byWidgetPredicate((widget) {
    if (widget is! Text) return false;
    final match = RegExp(r'^(\d+)米$').firstMatch(widget.data ?? '');
    if (match == null) return false;
    return (int.parse(match.group(1)!) - expected).abs() <= tolerance;
  });
}

class _OfflineRouteClient extends ValhallaRouteClient {
  @override
  Future<NavigationRoute> route({
    required String baseUrl,
    required List<LatLng> locations,
  }) async {
    throw const ValhallaRouteException('无法连接路径规划服务', unreachable: true);
  }
}

class _MemoryRouteLegStore implements RouteLegStore {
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
