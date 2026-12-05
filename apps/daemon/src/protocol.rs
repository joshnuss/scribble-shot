//! Protocol v1 message types. See packages/protocol/protocol.md.

use serde::{Deserialize, Serialize};

pub const PROTOCOL_VERSION: u32 = 1;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Tool {
    Pen,
    Marker,
    Highlighter,
}

/// A committed stroke. `seq` is assigned by the daemon and absent in client messages.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Stroke {
    pub id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub seq: Option<u64>,
    pub tool: Tool,
    pub color: String,
    pub width: f32,
    pub points: Vec<[f32; 3]>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DocSummary {
    pub id: String,
    pub title: String,
    pub width: u32,
    pub height: u32,
    pub image_sha256: String,
    pub created_at: String,
    pub updated_at: String,
    pub revision: u64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DocSnapshot {
    #[serde(flatten)]
    pub summary: DocSummary,
    pub strokes: Vec<Stroke>,
    pub can_undo: bool,
    pub can_redo: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub annotation_return: Option<crate::returns::ReturnStatus>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case", rename_all_fields = "camelCase")]
pub enum ClientMsg {
    Hello {
        protocol: u32,
        client_id: String,
        #[serde(default)]
        device_name: Option<String>,
    },
    AddStroke {
        doc_id: String,
        op_id: String,
        stroke: Stroke,
    },
    Erase {
        doc_id: String,
        op_id: String,
        stroke_ids: Vec<String>,
    },
    Undo {
        doc_id: String,
        op_id: String,
    },
    Redo {
        doc_id: String,
        op_id: String,
    },
    CloseDoc {
        doc_id: String,
        op_id: String,
    },
    StrokePreview {
        doc_id: String,
        stroke_id: String,
        tool: Tool,
        color: String,
        width: f32,
        points: Vec<[f32; 3]>,
    },
    StrokePreviewCancel {
        doc_id: String,
        stroke_id: String,
    },
    Cursor {
        doc_id: Option<String>,
        #[serde(default)]
        x: f32,
        #[serde(default)]
        y: f32,
        #[serde(default)]
        hover: bool,
    },
    CopyToClipboard {
        doc_id: String,
        request_id: String,
    },
    Sync {
        doc_id: String,
    },
    /// Sent only after the client has selected the document and decoded its image.
    DocOpened {
        doc_id: String,
    },
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case", rename_all_fields = "camelCase")]
pub enum ServerMsg {
    Welcome {
        protocol: u32,
        server_id: String,
        client_id: String,
        documents: Vec<DocSnapshot>,
    },
    DocAdded {
        document: DocSnapshot,
        /// Transient arrival metadata, not part of the persisted document.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        origin: Option<String>,
    },
    DocClosed {
        doc_id: String,
    },
    Applied {
        doc_id: String,
        revision: u64,
        op_id: String,
        client_id: String,
        add: Vec<Stroke>,
        remove: Vec<String>,
        can_undo: bool,
        can_redo: bool,
    },
    Ack {
        doc_id: String,
        op_id: String,
        revision: u64,
    },
    Rejected {
        doc_id: String,
        op_id: String,
        reason: String,
    },
    DocSnapshot {
        document: DocSnapshot,
    },
    StrokePreview {
        doc_id: String,
        stroke_id: String,
        tool: Tool,
        color: String,
        width: f32,
        points: Vec<[f32; 3]>,
        client_id: String,
    },
    StrokePreviewCancel {
        doc_id: String,
        stroke_id: String,
        client_id: String,
    },
    Cursor {
        doc_id: Option<String>,
        x: f32,
        y: f32,
        hover: bool,
        client_id: String,
    },
    PeerLeft {
        client_id: String,
    },
    ClipboardResult {
        request_id: String,
        ok: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        error: Option<String>,
    },
    Error {
        message: String,
    },
}

/// `[A-Za-z0-9_-]{1,64}`
pub fn valid_id(id: &str) -> bool {
    !id.is_empty() && id.len() <= 64 && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

/// Parses `#RRGGBBAA` into bytes.
pub fn parse_color(color: &str) -> Option<[u8; 4]> {
    let hex = color.strip_prefix('#')?;
    if hex.len() != 8 || !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    let mut out = [0u8; 4];
    for (i, byte) in out.iter_mut().enumerate() {
        *byte = u8::from_str_radix(&hex[i * 2..i * 2 + 2], 16).ok()?;
    }
    Some(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Every fixture message must parse as the type its direction says, and survive a round trip.
    #[test]
    fn parses_shared_message_fixtures() {
        let raw = include_str!("../../../packages/protocol/fixtures/messages.json");
        let fixtures: serde_json::Value = serde_json::from_str(raw).unwrap();
        let mut count = 0;
        for msg in fixtures["clientToServer"].as_array().unwrap() {
            let parsed: ClientMsg =
                serde_json::from_value(msg.clone()).unwrap_or_else(|e| panic!("client fixture {msg}: {e}"));
            assert_eq!(serde_json::from_value::<ClientMsg>(serde_json::to_value(&parsed).unwrap()).unwrap(), parsed);
            count += 1;
        }
        for msg in fixtures["serverToClient"].as_array().unwrap() {
            let parsed: ServerMsg =
                serde_json::from_value(msg.clone()).unwrap_or_else(|e| panic!("server fixture {msg}: {e}"));
            // Server output must match the fixture exactly, so Dart can rely on it.
            // (Through a string: f32 values print as their shortest form, as on the wire.)
            let wire: serde_json::Value = serde_json::from_str(&serde_json::to_string(&parsed).unwrap()).unwrap();
            assert_eq!(&wire, msg, "server fixture round trip");
            count += 1;
        }
        assert!(count >= 20);
    }

    #[test]
    fn color_parsing() {
        assert_eq!(parse_color("#E53935FF"), Some([0xE5, 0x39, 0x35, 0xFF]));
        assert_eq!(parse_color("#E53935"), None);
        assert_eq!(parse_color("E53935FF"), None);
        assert_eq!(parse_color("#E5393GFF"), None);
    }
}
