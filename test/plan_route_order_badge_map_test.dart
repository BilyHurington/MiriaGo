import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:miriago/map/pilgrimage_map_screen.dart';
import 'package:miriago/map/plan_route_layer.dart';
import 'package:miriago/plan/pilgrimage_models.dart';
import 'package:miriago/plan/pilgrimage_plan_controller.dart';

const _work = PilgrimageWork(
  id: 'work',
  title: '作品',
  subtitle: '',
  city: '',
  source: WorkSource.manual,
);

PilgrimagePoint _point(String id, int order, double lat) => PilgrimagePoint(
  id: id,
  work: _work,
  name: id,
  subtitle: '',
  position: LatLng(lat, 135.8),
  episodeLabel: '',
  referenceLabel: '',
  groupId: 'group',
  groupOrderIndex: order,
);

void main() {
  for (final thumbnails in [false, true]) {
    testWidgets('each point drawn alone carries its number from zoom 16 '
        '(thumbnails: $thumbnails)', (tester) async {
      final now = DateTime(2026);
      final controller = PilgrimagePlanController(
        plan: PilgrimagePlan(
          id: 'plan',
          name: '计划',
          area: '',
          works: const [_work],
          groups: [
            PilgrimagePlanGroup(
              id: 'group',
              name: '片区',
              orderIndex: 0,
              orderMode: PlanGroupOrderMode.manual,
              createdAt: now,
            ),
          ],
          points: [
            _point('a', 0, 34.8900),
            _point('b', 1, 34.8910),
            // On top of b: clustered with it until zoomed far in.
            _point('c', 2, 34.89101),
          ],
          createdAt: now,
          updatedAt: now,
        ),
      );
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: PilgrimageMapScreen(
            controller: controller,
            settings: AppSettings(mapShowThumbnailMarkers: thumbnails),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final map = tester.widget<FlutterMap>(find.byType(FlutterMap));

      map.mapController!.move(const LatLng(34.8905, 135.8), 15);
      await tester.pumpAndSettle();
      expect(find.byType(PlanRouteOrderBadge), findsNothing);

      map.mapController!.move(const LatLng(34.8905, 135.8), 16.5);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('plan-route-order-a')), findsOneWidget);
      // b and c share a cluster, which shows no numbers.
      expect(find.byKey(const ValueKey('plan-route-order-b')), findsNothing);
      expect(find.byKey(const ValueKey('plan-route-order-c')), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }
}
