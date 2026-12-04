//! Stroke outlines, specified in packages/protocol/protocol.md#stroke-geometry and mirrored in
//! packages/annotation/lib/src/geometry.dart. Both renderers fill these polygons.

use crate::protocol::{Stroke, Tool};

pub const DISC_SEGMENTS: usize = 24;
pub const HIGHLIGHTER_OPACITY: f32 = 0.35;

pub type Polygon = Vec<[f64; 2]>;

pub fn radius(tool: Tool, width: f32, pressure: f32) -> f64 {
    let half = width as f64 / 2.0;
    match tool {
        Tool::Pen => half * (0.3 + 0.7 * pressure as f64),
        Tool::Marker | Tool::Highlighter => half,
    }
}

/// Opacity the stroke's layer is composited with.
pub fn opacity(tool: Tool, alpha: u8) -> f32 {
    let a = alpha as f32 / 255.0;
    if tool == Tool::Highlighter { a * HIGHLIGHTER_OPACITY } else { a }
}

pub fn outline(stroke: &Stroke) -> Vec<Polygon> {
    let pts: Vec<(f64, f64, f64)> = stroke
        .points
        .iter()
        .map(|[x, y, p]| (*x as f64, *y as f64, radius(stroke.tool, stroke.width, *p)))
        .collect();
    let mut polys = Vec::with_capacity(pts.len() * 2);
    for &(x, y, r) in &pts {
        polys.push(
            (0..DISC_SEGMENTS)
                .map(|k| {
                    let a = 2.0 * std::f64::consts::PI * k as f64 / DISC_SEGMENTS as f64;
                    [x + r * a.cos(), y + r * a.sin()]
                })
                .collect(),
        );
    }
    for w in pts.windows(2) {
        let ((x1, y1, r1), (x2, y2, r2)) = (w[0], w[1]);
        let (dx, dy) = (x2 - x1, y2 - y1);
        let d = (dx * dx + dy * dy).sqrt();
        if d <= (r1 - r2).abs() {
            continue;
        }
        let (ux, uy) = (dx / d, dy / d);
        let cos = (r1 - r2) / d;
        let sin = (1.0 - cos * cos).sqrt();
        let n_plus = [ux * cos - uy * sin, ux * sin + uy * cos];
        let n_minus = [ux * cos + uy * sin, -ux * sin + uy * cos];
        polys.push(vec![
            [x1 + r1 * n_plus[0], y1 + r1 * n_plus[1]],
            [x2 + r2 * n_plus[0], y2 + r2 * n_plus[1]],
            [x2 + r2 * n_minus[0], y2 + r2 * n_minus[1]],
            [x1 + r1 * n_minus[0], y1 + r1 * n_minus[1]],
        ]);
    }
    for poly in &mut polys {
        if signed_area(poly) < 0.0 {
            poly.reverse();
        }
    }
    polys
}

pub fn signed_area(poly: &[[f64; 2]]) -> f64 {
    let n = poly.len();
    (0..n)
        .map(|i| {
            let (a, b) = (poly[i], poly[(i + 1) % n]);
            a[0] * b[1] - b[0] * a[1]
        })
        .sum::<f64>()
        / 2.0
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The shared fixture is the contract with the Dart renderer.
    #[test]
    fn matches_shared_geometry_fixture() {
        let raw = include_str!("../../../packages/protocol/fixtures/geometry.json");
        let cases: serde_json::Value = serde_json::from_str(raw).unwrap();
        for case in cases["cases"].as_array().unwrap() {
            let stroke: Stroke = serde_json::from_value(case["stroke"].clone()).unwrap();
            let expected: Vec<Polygon> = serde_json::from_value(case["polygons"].clone()).unwrap();
            let actual = outline(&stroke);
            assert_eq!(actual.len(), expected.len(), "{}", case["name"]);
            for (a, e) in actual.iter().zip(&expected) {
                assert_eq!(a.len(), e.len());
                for (pa, pe) in a.iter().zip(e) {
                    assert!((pa[0] - pe[0]).abs() < 1e-6 && (pa[1] - pe[1]).abs() < 1e-6, "{}", case["name"]);
                }
            }
        }
    }

    #[test]
    fn tangent_quad_touches_both_discs() {
        let s = Stroke {
            id: "s".into(),
            seq: None,
            tool: Tool::Pen,
            color: "#000000FF".into(),
            width: 10.0,
            points: vec![[0.0, 0.0, 1.0], [20.0, 5.0, 0.0]],
        };
        let polys = outline(&s);
        assert_eq!(polys.len(), 3);
        let (r1, r2) = (5.0, 1.5);
        for v in &polys[2] {
            let d1 = (v[0].powi(2) + v[1].powi(2)).sqrt();
            let d2 = ((v[0] - 20.0).powi(2) + (v[1] - 5.0).powi(2)).sqrt();
            assert!((d1 - r1).abs() < 1e-9 || (d2 - r2).abs() < 1e-9);
        }
        assert!(polys.iter().all(|p| signed_area(p) > 0.0));
    }

    #[test]
    fn contained_disc_adds_no_quad() {
        let s = Stroke {
            id: "s".into(),
            seq: None,
            tool: Tool::Pen,
            color: "#000000FF".into(),
            width: 10.0,
            points: vec![[0.0, 0.0, 1.0], [1.0, 0.0, 0.0], [1.0, 0.0, 0.0]],
        };
        assert_eq!(outline(&s).len(), 3);
    }
}
