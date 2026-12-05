//! In-memory documents backed by `data_dir/docs/<id>/{image.png,doc.json}`.

use std::collections::{HashMap, HashSet};
use std::fs;
use std::io::Cursor;
use std::path::PathBuf;
use std::time::{Duration, SystemTime};

use image::ImageEncoder;
use image::codecs::png::{CompressionType, FilterType, PngEncoder};

use crate::config::{Paths, now_rfc3339, random_hex, sha256_hex, write_private};
use crate::model::Document;
use crate::protocol::DocSummary;

pub const MAX_UPLOAD_BYTES: usize = 50 * 1024 * 1024;
pub const MAX_SIDE: u32 = 16_384;
pub const MAX_PIXELS: u64 = 100_000_000;

pub struct Store {
    paths: Paths,
    pub docs: HashMap<String, Document>,
    dirty: HashSet<String>,
}

/// Decodes an untrusted image with size limits and re-encodes it as PNG (dropping metadata).
pub fn normalize_image(bytes: &[u8]) -> Result<(Vec<u8>, u32, u32), String> {
    if bytes.len() > MAX_UPLOAD_BYTES {
        return Err("image too large".into());
    }
    let mut reader =
        image::ImageReader::new(Cursor::new(bytes)).with_guessed_format().map_err(|e| format!("read image: {e}"))?;
    let mut limits = image::Limits::default();
    limits.max_image_width = Some(MAX_SIDE);
    limits.max_image_height = Some(MAX_SIDE);
    limits.max_alloc = Some(1024 * 1024 * 1024);
    reader.limits(limits);
    let img = reader.decode().map_err(|e| format!("decode image: {e}"))?;
    let (w, h) = (img.width(), img.height());
    if w == 0 || h == 0 || w as u64 * h as u64 > MAX_PIXELS {
        return Err("unsupported image dimensions".into());
    }
    let rgba = img.into_rgba8();
    let mut out = Vec::new();
    PngEncoder::new_with_quality(&mut out, CompressionType::Fast, FilterType::Adaptive)
        .write_image(&rgba, w, h, image::ExtendedColorType::Rgba8)
        .map_err(|e| format!("encode png: {e}"))?;
    Ok((out, w, h))
}

impl Store {
    pub fn load(paths: Paths) -> Store {
        let mut docs = HashMap::new();
        if let Ok(entries) = fs::read_dir(paths.docs_dir()) {
            for entry in entries.flatten() {
                let json = entry.path().join("doc.json");
                match fs::read_to_string(&json)
                    .map_err(|e| e.to_string())
                    .and_then(|s| serde_json::from_str::<Document>(&s).map_err(|e| e.to_string()))
                {
                    Ok(doc) => {
                        docs.insert(doc.summary.id.clone(), doc);
                    }
                    Err(e) => tracing::warn!(path = %json.display(), error = %e, "skipping unreadable document"),
                }
            }
        }
        tracing::info!(count = docs.len(), "loaded documents");
        Store { paths, docs, dirty: HashSet::new() }
    }

    pub fn image_path(&self, id: &str) -> PathBuf {
        self.paths.docs_dir().join(id).join("image.png")
    }

    /// Stores an already normalized PNG as a new open document.
    pub fn create(
        &mut self,
        title: &str,
        png: &[u8],
        width: u32,
        height: u32,
        annotation_return: Option<crate::returns::ReturnRequest>,
    ) -> std::io::Result<&Document> {
        if annotation_return.as_ref().is_some_and(|r| {
            self.docs.values().any(|d| d.annotation_return.as_ref().is_some_and(|old| old.request_id == r.request_id))
        }) {
            return Err(std::io::Error::new(std::io::ErrorKind::AlreadyExists, "return request already exists"));
        }
        let id = random_hex(8);
        write_private(&self.image_path(&id), png)?;
        let now = now_rfc3339();
        let mut doc = Document::new(DocSummary {
            id: id.clone(),
            title: title.chars().take(200).collect(),
            width,
            height,
            image_sha256: sha256_hex(png),
            created_at: now.clone(),
            updated_at: now,
            revision: 0,
        });
        doc.annotation_return = annotation_return;
        // Written now, not by the batched flush, so a crash right after a capture cannot lose the session.
        write_private(
            &self.paths.docs_dir().join(&id).join("doc.json"),
            serde_json::to_string(&doc).unwrap().as_bytes(),
        )?;
        self.docs.insert(id.clone(), doc);
        Ok(&self.docs[&id])
    }

    pub fn open_docs(&self) -> Vec<&Document> {
        let mut docs: Vec<&Document> = self.docs.values().filter(|d| !d.closed).collect();
        docs.sort_by(|a, b| a.summary.created_at.cmp(&b.summary.created_at).then(a.summary.id.cmp(&b.summary.id)));
        docs
    }

    pub fn mark_dirty(&mut self, id: &str) {
        self.dirty.insert(id.to_string());
    }

    /// Serializes dirty documents so they can be written outside the lock.
    pub fn take_dirty(&mut self) -> Vec<(PathBuf, String)> {
        self.dirty
            .drain()
            .filter_map(|id| {
                let doc = self.docs.get(&id)?;
                Some((self.paths.docs_dir().join(&id).join("doc.json"), serde_json::to_string(doc).unwrap()))
            })
            .collect()
    }

    /// Forgets closed documents older than `days` and returns their directories for deletion.
    pub fn expire(&mut self, days: u64) -> Vec<PathBuf> {
        let cutoff = SystemTime::now() - Duration::from_secs(days * 86_400);
        let expired: Vec<String> = self
            .docs
            .values()
            .filter(|d| {
                d.closed
                    && !d
                        .annotation_return
                        .as_ref()
                        .is_some_and(|r| r.completion.as_ref().is_some_and(|c| !c.delivered))
                    && d.closed_at.as_deref().and_then(|t| humantime::parse_rfc3339(t).ok()).is_none_or(|t| t < cutoff)
            })
            .map(|d| d.summary.id.clone())
            .collect();
        expired
            .into_iter()
            .map(|id| {
                self.docs.remove(&id);
                self.dirty.remove(&id);
                self.paths.docs_dir().join(id)
            })
            .collect()
    }
}

pub fn write_docs(files: Vec<(PathBuf, String)>) {
    for (path, json) in files {
        if let Err(e) = write_private(&path, json.as_bytes()) {
            tracing::error!(path = %path.display(), error = %e, "failed to save document");
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn normalize_rejects_garbage_and_oversized_images() {
        assert!(normalize_image(b"not an image").is_err());
        // A PNG header that claims 20000 x 20000 pixels.
        let mut png = Vec::new();
        PngEncoder::new(&mut png).write_image(&[0u8; 4], 1, 1, image::ExtendedColorType::Rgba8).unwrap();
        png[16..20].copy_from_slice(&20_000u32.to_be_bytes());
        png[20..24].copy_from_slice(&20_000u32.to_be_bytes());
        assert!(normalize_image(&png).is_err());
    }

    #[test]
    fn normalize_converts_jpeg_to_png() {
        let mut jpeg = Vec::new();
        image::codecs::jpeg::JpegEncoder::new(&mut jpeg)
            .write_image(&[200u8; 3 * 8 * 4], 8, 4, image::ExtendedColorType::Rgb8)
            .unwrap();
        let (png, w, h) = normalize_image(&jpeg).unwrap();
        assert_eq!((w, h), (8, 4));
        assert_eq!(&png[1..4], b"PNG");
    }
}
