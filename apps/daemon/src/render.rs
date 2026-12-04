//! Flattens a document's strokes onto its original image at full resolution.

use tiny_skia::{FillRule, Paint, PathBuilder, Pixmap, PixmapPaint, Transform};

use crate::geometry::{opacity, outline};
use crate::protocol::{Stroke, parse_color};

/// Decodes a stored PNG into a premultiplied pixmap.
pub fn load_pixmap(png: &[u8]) -> Result<Pixmap, String> {
    Pixmap::decode_png(png).map_err(|e| format!("decode image: {e}"))
}

/// Draws `strokes` (in the given order) onto `base`.
pub fn draw_strokes(base: &mut Pixmap, strokes: &[Stroke]) {
    for stroke in strokes {
        let Some([r, g, b, a]) = parse_color(&stroke.color) else { continue };
        let polys = outline(stroke);
        // Bounding box, clipped to the image, so each stroke's layer is only as big as the stroke.
        let (mut x0, mut y0, mut x1, mut y1) = (f64::MAX, f64::MAX, f64::MIN, f64::MIN);
        for p in polys.iter().flatten() {
            x0 = x0.min(p[0]);
            y0 = y0.min(p[1]);
            x1 = x1.max(p[0]);
            y1 = y1.max(p[1]);
        }
        let left = (x0.floor() - 1.0).max(0.0) as i32;
        let top = (y0.floor() - 1.0).max(0.0) as i32;
        let right = (x1.ceil() + 1.0).min(base.width() as f64) as i32;
        let bottom = (y1.ceil() + 1.0).min(base.height() as f64) as i32;
        if right <= left || bottom <= top {
            continue;
        }
        let Some(mut layer) = Pixmap::new((right - left) as u32, (bottom - top) as u32) else { continue };
        let mut pb = PathBuilder::new();
        for poly in &polys {
            pb.move_to((poly[0][0] - left as f64) as f32, (poly[0][1] - top as f64) as f32);
            for p in &poly[1..] {
                pb.line_to((p[0] - left as f64) as f32, (p[1] - top as f64) as f32);
            }
            pb.close();
        }
        let Some(path) = pb.finish() else { continue };
        let mut paint = Paint::default();
        paint.set_color_rgba8(r, g, b, 255);
        paint.anti_alias = true;
        // All polygons share a winding direction, so non-zero filling draws their union.
        layer.fill_path(&path, &paint, FillRule::Winding, Transform::identity(), None);
        base.draw_pixmap(
            left,
            top,
            layer.as_ref(),
            &PixmapPaint { opacity: opacity(stroke.tool, a), ..PixmapPaint::default() },
            Transform::identity(),
            None,
        );
    }
}

pub fn export_png(original_png: &[u8], strokes: &[Stroke]) -> Result<Vec<u8>, String> {
    let mut pixmap = load_pixmap(original_png)?;
    draw_strokes(&mut pixmap, strokes);
    pixmap.encode_png().map_err(|e| format!("encode png: {e}"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::protocol::Tool;

    fn white_png(w: u32, h: u32) -> Vec<u8> {
        let mut p = Pixmap::new(w, h).unwrap();
        p.fill(tiny_skia::Color::WHITE);
        p.encode_png().unwrap()
    }

    fn pixel(p: &Pixmap, x: u32, y: u32) -> [u8; 4] {
        let c = p.pixel(x, y).unwrap().demultiply();
        [c.red(), c.green(), c.blue(), c.alpha()]
    }

    fn stroke(tool: Tool, color: &str, points: Vec<[f32; 3]>) -> Stroke {
        Stroke { id: "s".into(), seq: Some(1), tool, color: color.into(), width: 10.0, points }
    }

    #[test]
    fn export_keeps_resolution_and_places_strokes_in_image_space() {
        let png = white_png(300, 200);
        let s = stroke(Tool::Marker, "#FF0000FF", vec![[50.0, 100.0, 1.0], [250.0, 100.0, 1.0]]);
        let out = export_png(&png, &[s]).unwrap();
        let p = Pixmap::decode_png(&out).unwrap();
        assert_eq!((p.width(), p.height()), (300, 200));
        assert_eq!(pixel(&p, 150, 100), [255, 0, 0, 255]); // on the line
        assert_eq!(pixel(&p, 150, 103), [255, 0, 0, 255]); // inside the 5 px radius
        assert_eq!(pixel(&p, 150, 107), [255, 255, 255, 255]); // outside it
        assert_eq!(pixel(&p, 40, 100), [255, 255, 255, 255]); // before the round cap
    }

    #[test]
    fn translucent_stroke_does_not_darken_where_it_overlaps_itself() {
        let png = white_png(100, 100);
        // A highlighter stroke that doubles back over itself.
        let s = stroke(
            Tool::Highlighter,
            "#0000FFFF",
            vec![[10.0, 50.0, 1.0], [90.0, 50.0, 1.0], [10.0, 50.0, 1.0], [50.0, 50.0, 1.0]],
        );
        let mut p = load_pixmap(&png).unwrap();
        draw_strokes(&mut p, &[s]);
        let once = pixel(&p, 70, 50);
        let thrice = pixel(&p, 30, 50);
        assert_eq!(once, thrice);
        // 35 % blue over white.
        let expected_rg = (255.0 * (1.0 - 0.35_f32)).round() as i32;
        assert!((once[0] as i32 - expected_rg).abs() <= 1, "{once:?}");
        assert_eq!(once[2], 255);
    }

    #[test]
    fn strokes_off_the_image_are_clipped() {
        let png = white_png(50, 50);
        let s = stroke(Tool::Pen, "#000000FF", vec![[-40.0, -40.0, 1.0], [-20.0, -20.0, 1.0]]);
        let out = export_png(&png, &[s]).unwrap();
        assert_eq!(out, export_png(&png, &[]).unwrap());
    }
}
