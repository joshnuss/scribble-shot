import 'dart:math';

import 'model.dart';

typedef Vertex = ({double x, double y});
typedef Polygon = List<Vertex>;

double strokeRadius(Brush tool, double width, double pressure) =>
    width / 2 * (tool == Brush.pen ? 0.3 + 0.7 * pressure : 1);

double strokeOpacity(Stroke stroke) =>
    int.parse(stroke.color.substring(7, 9), radix: 16) /
    255 *
    (stroke.tool == Brush.highlighter ? 0.35 : 1);

/// Same image-space polygon contract as the Rust exporter; no smoothing during rendering.
List<Polygon> outline(Stroke stroke) {
  final points = stroke.points;
  final radii = points
      .map((p) => strokeRadius(stroke.tool, stroke.width, p.pressure))
      .toList();
  final polygons = <Polygon>[];
  for (var i = 0; i < points.length; i++) {
    polygons.add(
      List.generate(
        24,
        (k) => (
          x: points[i].x + radii[i] * cos(2 * pi * k / 24),
          y: points[i].y + radii[i] * sin(2 * pi * k / 24),
        ),
      ),
    );
  }
  for (var i = 0; i + 1 < points.length; i++) {
    final a = points[i], b = points[i + 1];
    final ra = radii[i], rb = radii[i + 1];
    final dx = b.x - a.x, dy = b.y - a.y;
    final distance = sqrt(dx * dx + dy * dy);
    if (distance <= (ra - rb).abs()) continue;
    final cosine = (ra - rb) / distance,
        sine = sqrt(1 - pow((ra - rb) / distance, 2));
    final nx = dx / distance * cosine - dy / distance * sine;
    final ny = dx / distance * sine + dy / distance * cosine;
    final mx = dx / distance * cosine + dy / distance * sine;
    final my = -dx / distance * sine + dy / distance * cosine;
    polygons.add([
      (x: a.x + ra * nx, y: a.y + ra * ny),
      (x: b.x + rb * nx, y: b.y + rb * ny),
      (x: b.x + rb * mx, y: b.y + rb * my),
      (x: a.x + ra * mx, y: a.y + ra * my),
    ]);
  }
  return polygons.map((polygon) {
    var area = 0.0;
    for (var i = 0; i < polygon.length; i++) {
      final a = polygon[i], b = polygon[(i + 1) % polygon.length];
      area += a.x * b.y - b.x * a.y;
    }
    return area < 0 ? polygon.reversed.toList() : polygon;
  }).toList();
}

/// Whole-stroke erasing against the actual rendered polygons, including tapered edges.
bool hitsStroke(Stroke stroke, double x, double y) {
  for (final polygon in outline(stroke)) {
    var inside = false;
    for (var i = 0, j = polygon.length - 1; i < polygon.length; j = i++) {
      final a = polygon[i], b = polygon[j];
      if ((a.y > y) != (b.y > y) &&
          x < (b.x - a.x) * (y - a.y) / (b.y - a.y) + a.x)
        inside = !inside;
    }
    if (inside) return true;
  }
  return false;
}
