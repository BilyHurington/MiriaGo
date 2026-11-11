import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';

import '../app_theme.dart';
import '../plan/plan_group_utils.dart';
import 'map_colors.dart';

/// Groups closer than this (straight line from the last point of one to the
/// first point of the next) are joined on the map; farther groups usually
/// need a train or bus, so no walking line is drawn.
const planRouteGroupGapMeters = 1500.0;

/// Zoom from which each point shows its place in the group's order.
const planRouteOrderLabelMinZoom = 16.0;

/// The walking path between two stops, when one is known (cached route
/// legs); null draws a straight line.
typedef PlanRouteLegLookup = List<LatLng>? Function(LatLng from, LatLng to);

enum PlanRouteSegmentKind { withinGroup, betweenGroups }

class PlanRouteSegment {
  const PlanRouteSegment({
    required this.kind,
    required this.from,
    required this.to,
    required this.points,
    required this.followsStreets,
    required this.done,
    required this.color,
  });

  final PlanRouteSegmentKind kind;
  final LatLng from;
  final LatLng to;

  /// What to draw: the cached walking path, or just [from] and [to].
  final List<LatLng> points;

  /// Whether [points] is a walking path rather than a straight line.
  final bool followsStreets;

  /// Both ends visited.
  final bool done;
  final Color color;
}

class PlanRouteStopLabel {
  const PlanRouteStopLabel({
    required this.pointId,
    required this.position,
    required this.order,
    required this.color,
    required this.done,
  });

  final String pointId;
  final LatLng position;
  final int order;
  final Color color;
  final bool done;
}

class PlanRoute {
  const PlanRoute({required this.segments, required this.labels});

  final List<PlanRouteSegment> segments;
  final List<PlanRouteStopLabel> labels;

  bool get isEmpty => segments.isEmpty && labels.isEmpty;
}

/// The plan's itinerary in plan order: each group's points joined in order,
/// and consecutive groups joined when they are within
/// [planRouteGroupGapMeters]. Ungrouped points have no order and are left
/// out. Group colours match [groupAreaPolygons] (by index in [groups]).
PlanRoute buildPlanRoute(
  List<PlanGroupBucket> groups, {
  required Set<String> completedPointIds,
  PlanRouteLegLookup? legLookup,
  bool connectGroups = true,
  Color Function(int groupIndex) colorAt = planGroupMapColorAt,
}) {
  const distance = Distance();
  final segments = <PlanRouteSegment>[];
  final labels = <PlanRouteStopLabel>[];
  ({LatLng position, bool done})? previousGroupEnd;

  PlanRouteSegment segment(
    PlanRouteSegmentKind kind,
    LatLng from,
    LatLng to, {
    required bool done,
    required Color color,
  }) {
    final path = legLookup?.call(from, to);
    final followsStreets = path != null && path.length >= 2;
    return PlanRouteSegment(
      kind: kind,
      from: from,
      to: to,
      // The service snaps the ends onto the street; join them to the
      // markers.
      points: followsStreets
          ? [if (path.first != from) from, ...path, if (path.last != to) to]
          : [from, to],
      followsStreets: followsStreets,
      done: done,
      color: color,
    );
  }

  for (var index = 0; index < groups.length; index += 1) {
    final group = groups[index];
    if (group.isUngrouped) continue;
    final stops = group.points
        .where((point) => point.hasCoordinate)
        .toList(growable: false);
    if (stops.isEmpty) continue;
    final color = colorAt(index);

    final end = previousGroupEnd;
    final first = stops.first;
    final firstDone = completedPointIds.contains(first.id);
    if (connectGroups &&
        end != null &&
        distance.as(LengthUnit.Meter, end.position, first.position) <=
            planRouteGroupGapMeters) {
      segments.add(
        segment(
          PlanRouteSegmentKind.betweenGroups,
          end.position,
          first.position,
          done: end.done && firstDone,
          color: MapColors.readable(AppColors.textSecondary),
        ),
      );
    }

    for (var stop = 0; stop < stops.length; stop += 1) {
      final point = stops[stop];
      final done = completedPointIds.contains(point.id);
      labels.add(
        PlanRouteStopLabel(
          pointId: point.id,
          position: point.position,
          order: stop + 1,
          color: color,
          done: done,
        ),
      );
      if (stop == 0) continue;
      final previous = stops[stop - 1];
      segments.add(
        segment(
          PlanRouteSegmentKind.withinGroup,
          previous.position,
          point.position,
          done: done && completedPointIds.contains(previous.id),
          color: color,
        ),
      );
    }
    previousGroupEnd = (
      position: stops.last.position,
      done: completedPointIds.contains(stops.last.id),
    );
  }
  return PlanRoute(segments: segments, labels: labels);
}

/// Draws a [PlanRoute]'s lines; goes under the point markers.
class PlanRouteLayer extends StatelessWidget {
  const PlanRouteLayer({required this.route, super.key});

  final PlanRoute route;

  @override
  Widget build(BuildContext context) {
    return PolylineLayer(
      key: const ValueKey('plan-route-lines'),
      polylines: [for (final segment in route.segments) _polyline(segment)],
    );
  }

  static Polyline _polyline(PlanRouteSegment segment) {
    final between = segment.kind == PlanRouteSegmentKind.betweenGroups;
    final alpha = segment.done ? 0.35 : (between ? 0.75 : 0.9);
    return Polyline(
      points: segment.points,
      color: segment.color.withValues(alpha: alpha),
      strokeWidth: between ? 2.5 : (segment.followsStreets ? 4 : 3),
      borderColor: segment.followsStreets
          ? Colors.white.withValues(alpha: segment.done ? 0.3 : 0.75)
          : Colors.transparent,
      borderStrokeWidth: segment.followsStreets ? 1.5 : 0,
      pattern: segment.followsStreets
          ? const StrokePattern.solid()
          : StrokePattern.dashed(segments: between ? [6, 6] : [10, 6]),
    );
  }
}

/// A [PlanRoute]'s order numbers, once zoomed in far enough to tell points
/// apart. Goes over the point markers, centred on their top-left corner, so
/// a marker does not hide its number; [markerSize] is the markers' size on
/// screen.
class PlanRouteOrderLabels extends StatelessWidget {
  const PlanRouteOrderLabels({
    required this.route,
    required this.markerSize,
    this.shownPointIds,
    super.key,
  });

  final PlanRoute route;
  final double markerSize;

  /// The points drawn as their own marker; others (hidden, or inside a
  /// cluster) get no number. Null numbers every point.
  final Set<String>? shownPointIds;

  static const badgeSize = 18.0;

  @override
  Widget build(BuildContext context) {
    if (MapCamera.of(context).zoom < planRouteOrderLabelMinZoom) {
      return const SizedBox.shrink();
    }
    // Alignment(-1, -1) puts the badge's bottom-right corner on the point;
    // each further unit moves it by half its size.
    final offset = -markerSize / badgeSize;
    return MarkerLayer(
      key: const ValueKey('plan-route-order-labels'),
      markers: [
        for (final label in route.labels)
          if (shownPointIds?.contains(label.pointId) ?? true)
            Marker(
              point: label.position,
              width: badgeSize,
              height: badgeSize,
              alignment: Alignment(offset, offset),
              // Taps go to the point marker underneath.
              child: IgnorePointer(child: _OrderBadge(label: label)),
            ),
      ],
    );
  }
}

class _OrderBadge extends StatelessWidget {
  const _OrderBadge({required this.label});

  final PlanRouteStopLabel label;

  @override
  Widget build(BuildContext context) {
    final fill = label.done
        ? MapColors.readable(AppColors.textSecondary)
        : label.color;
    // Square, unlike the round cluster counts, so an order is not read as
    // a number of points.
    return DecoratedBox(
      decoration: BoxDecoration(
        color: fill,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: Colors.white, width: 1.5),
      ),
      child: Center(
        child: Text(
          '${label.order}',
          // White on every group colour, the plan page's accent included,
          // so the numbers look the same everywhere.
          style: TextStyle(
            color: Colors.white,
            fontSize: label.order >= 100 ? 7.5 : 10,
            fontWeight: FontWeight.w800,
            height: 1,
            letterSpacing: 0,
          ),
        ),
      ),
    );
  }
}
