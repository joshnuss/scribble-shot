//! The authoritative document model: strokes, shared history, revisions, and op de-duplication.
//! Pure logic with no I/O, so it is tested directly.

use std::collections::{BTreeMap, HashMap};

use serde::{Deserialize, Serialize};

use crate::protocol::{DocSnapshot, DocSummary, Stroke, parse_color, valid_id};

pub const MAX_POINTS: usize = 10_000;
pub const MAX_STROKES: usize = 20_000;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StoredStroke {
    pub stroke: Stroke,
    pub visible: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", rename_all_fields = "camelCase")]
pub enum HistoryEntry {
    Add { stroke_id: String },
    Erase { stroke_ids: Vec<String> },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Document {
    pub summary: DocSummary,
    pub closed: bool,
    pub closed_at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub annotation_return: Option<crate::returns::ReturnRequest>,
    /// Every stroke that can still become visible through undo or redo.
    pub strokes: BTreeMap<String, StoredStroke>,
    pub history: Vec<HistoryEntry>,
    /// Entries `history[..undo_len]` are applied; the rest can be redone.
    pub undo_len: usize,
    pub next_seq: u64,
    /// opId → revision at which it was applied (or acknowledged as a no-op).
    pub applied_ops: HashMap<String, u64>,
}

/// An op from a client, already parsed out of its message.
#[derive(Debug, Clone)]
pub enum Op {
    AddStroke(Stroke),
    Erase(Vec<String>),
    Undo,
    Redo,
    Close,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Outcome {
    /// The document changed. `revision` is the new revision.
    Applied { revision: u64, add: Vec<Stroke>, remove: Vec<String>, can_undo: bool, can_redo: bool },
    /// The document closed.
    Closed,
    /// Nothing changed (duplicate op, nothing to undo, erase of strokes already gone).
    Noop { revision: u64 },
    Rejected(String),
}

impl Document {
    pub fn new(summary: DocSummary) -> Self {
        Document {
            summary,
            closed: false,
            closed_at: None,
            annotation_return: None,
            strokes: BTreeMap::new(),
            history: Vec::new(),
            undo_len: 0,
            next_seq: 1,
            applied_ops: HashMap::new(),
        }
    }

    pub fn can_undo(&self) -> bool {
        self.undo_len > 0
    }

    pub fn can_redo(&self) -> bool {
        self.undo_len < self.history.len()
    }

    pub fn visible_strokes(&self) -> Vec<Stroke> {
        let mut out: Vec<Stroke> = self.strokes.values().filter(|s| s.visible).map(|s| s.stroke.clone()).collect();
        out.sort_by_key(|s| s.seq);
        out
    }

    pub fn snapshot(&self) -> DocSnapshot {
        DocSnapshot {
            summary: self.summary.clone(),
            strokes: self.visible_strokes(),
            can_undo: self.can_undo(),
            can_redo: self.can_redo(),
            annotation_return: self.annotation_return.as_ref().map(|r| r.status()),
        }
    }

    /// Applies an op. Ops with an already applied `op_id` are acknowledged without effect.
    pub fn apply(&mut self, op_id: &str, op: Op, now: &str) -> Outcome {
        if !valid_id(op_id) {
            return Outcome::Rejected("invalid opId".into());
        }
        if let Some(&revision) = self.applied_ops.get(op_id) {
            return Outcome::Noop { revision };
        }
        if self.closed {
            return Outcome::Rejected("document is closed".into());
        }
        let outcome = match op {
            Op::AddStroke(stroke) => self.add_stroke(stroke),
            Op::Erase(ids) => self.erase(ids),
            Op::Undo => self.undo(),
            Op::Redo => self.redo(),
            Op::Close => {
                self.closed = true;
                self.closed_at = Some(now.to_string());
                Outcome::Closed
            }
        };
        match &outcome {
            Outcome::Applied { revision, .. } => {
                self.summary.updated_at = now.to_string();
                self.applied_ops.insert(op_id.to_string(), *revision);
            }
            Outcome::Noop { revision } => {
                self.applied_ops.insert(op_id.to_string(), *revision);
            }
            Outcome::Closed => {
                self.applied_ops.insert(op_id.to_string(), self.summary.revision);
            }
            Outcome::Rejected(_) => {}
        }
        outcome
    }

    fn validate(&self, stroke: &Stroke) -> Result<(), String> {
        if !valid_id(&stroke.id) {
            return Err("invalid stroke id".into());
        }
        if self.strokes.contains_key(&stroke.id) {
            return Err("duplicate stroke id".into());
        }
        if self.strokes.len() >= MAX_STROKES {
            return Err("too many strokes".into());
        }
        if parse_color(&stroke.color).is_none() {
            return Err("invalid color".into());
        }
        if !(0.5..=512.0).contains(&stroke.width) {
            return Err("invalid width".into());
        }
        if stroke.points.is_empty() || stroke.points.len() > MAX_POINTS {
            return Err("invalid point count".into());
        }
        // Allow some slack outside the image so strokes that run off the edge are kept.
        let (w, h) = (self.summary.width as f32, self.summary.height as f32);
        for [x, y, p] in &stroke.points {
            if !x.is_finite() || !y.is_finite() || !p.is_finite() {
                return Err("non-finite point".into());
            }
            if *x < -w || *x > 2.0 * w || *y < -h || *y > 2.0 * h || !(0.0..=1.0).contains(p) {
                return Err("point out of range".into());
            }
        }
        Ok(())
    }

    fn add_stroke(&mut self, mut stroke: Stroke) -> Outcome {
        if let Err(reason) = self.validate(&stroke) {
            return Outcome::Rejected(reason);
        }
        self.truncate_redo();
        stroke.seq = Some(self.next_seq);
        self.next_seq += 1;
        self.history.push(HistoryEntry::Add { stroke_id: stroke.id.clone() });
        self.undo_len = self.history.len();
        self.strokes.insert(stroke.id.clone(), StoredStroke { stroke: stroke.clone(), visible: true });
        self.bump(vec![stroke], vec![])
    }

    fn erase(&mut self, ids: Vec<String>) -> Outcome {
        let mut targets: Vec<String> = Vec::new();
        for id in ids {
            if self.strokes.get(&id).is_some_and(|s| s.visible) && !targets.contains(&id) {
                targets.push(id);
            }
        }
        if targets.is_empty() {
            return Outcome::Noop { revision: self.summary.revision };
        }
        self.truncate_redo();
        for id in &targets {
            self.strokes.get_mut(id).unwrap().visible = false;
        }
        self.history.push(HistoryEntry::Erase { stroke_ids: targets.clone() });
        self.undo_len = self.history.len();
        self.bump(vec![], targets)
    }

    fn undo(&mut self) -> Outcome {
        if self.undo_len == 0 {
            return Outcome::Noop { revision: self.summary.revision };
        }
        self.undo_len -= 1;
        let entry = self.history[self.undo_len].clone();
        self.toggle(entry, false)
    }

    fn redo(&mut self) -> Outcome {
        if self.undo_len == self.history.len() {
            return Outcome::Noop { revision: self.summary.revision };
        }
        let entry = self.history[self.undo_len].clone();
        self.undo_len += 1;
        self.toggle(entry, true)
    }

    /// Applies (`forward`) or reverts an existing history entry.
    fn toggle(&mut self, entry: HistoryEntry, forward: bool) -> Outcome {
        let (ids, show) = match entry {
            HistoryEntry::Add { stroke_id } => (vec![stroke_id], forward),
            HistoryEntry::Erase { stroke_ids } => (stroke_ids, !forward),
        };
        let mut add = Vec::new();
        for id in &ids {
            let s = self.strokes.get_mut(id).expect("history references a known stroke");
            s.visible = show;
            if show {
                add.push(s.stroke.clone());
            }
        }
        if show { self.bump(add, vec![]) } else { self.bump(vec![], ids) }
    }

    /// Drops redoable entries and the strokes that only they could bring back.
    fn truncate_redo(&mut self) {
        for entry in self.history.drain(self.undo_len..) {
            if let HistoryEntry::Add { stroke_id } = entry {
                self.strokes.remove(&stroke_id);
            }
        }
    }

    fn bump(&mut self, add: Vec<Stroke>, remove: Vec<String>) -> Outcome {
        self.summary.revision += 1;
        Outcome::Applied {
            revision: self.summary.revision,
            add,
            remove,
            can_undo: self.can_undo(),
            can_redo: self.can_redo(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::protocol::Tool;

    fn doc() -> Document {
        Document::new(DocSummary {
            id: "d1".into(),
            title: "t".into(),
            width: 100,
            height: 50,
            image_sha256: "x".into(),
            created_at: "c".into(),
            updated_at: "c".into(),
            revision: 0,
        })
    }

    fn stroke(id: &str) -> Stroke {
        Stroke {
            id: id.into(),
            seq: None,
            tool: Tool::Pen,
            color: "#000000FF".into(),
            width: 4.0,
            points: vec![[1.0, 2.0, 0.5], [3.0, 4.0, 0.5]],
        }
    }

    fn visible(d: &Document) -> Vec<String> {
        d.visible_strokes().into_iter().map(|s| s.id).collect()
    }

    #[test]
    fn shared_history_undo_redo_across_clients() {
        let mut d = doc();
        // Tablet draws two strokes, desktop undoes one, tablet redoes it.
        d.apply("o1", Op::AddStroke(stroke("a")), "t");
        d.apply("o2", Op::AddStroke(stroke("b")), "t");
        assert_eq!(visible(&d), ["a", "b"]);
        let out = d.apply("o3", Op::Undo, "t");
        assert_eq!(
            out,
            Outcome::Applied { revision: 3, add: vec![], remove: vec!["b".into()], can_undo: true, can_redo: true }
        );
        let out = d.apply("o4", Op::Redo, "t");
        match out {
            Outcome::Applied { revision: 4, add, remove, can_redo: false, .. } => {
                assert_eq!(add[0].id, "b");
                assert_eq!(add[0].seq, Some(2), "redo restores the original z-order");
                assert!(remove.is_empty());
            }
            other => panic!("{other:?}"),
        }
    }

    #[test]
    fn undo_of_erase_restores_strokes_and_z_order() {
        let mut d = doc();
        d.apply("o1", Op::AddStroke(stroke("a")), "t");
        d.apply("o2", Op::AddStroke(stroke("b")), "t");
        d.apply("o3", Op::AddStroke(stroke("c")), "t");
        d.apply("o4", Op::Erase(vec!["a".into(), "c".into(), "a".into(), "missing".into()]), "t");
        assert_eq!(visible(&d), ["b"]);
        d.apply("o5", Op::Undo, "t");
        assert_eq!(visible(&d), ["a", "b", "c"]);
        d.apply("o6", Op::Undo, "t");
        assert_eq!(visible(&d), ["a", "b"]);
    }

    #[test]
    fn new_op_after_undo_clears_redo_and_forgets_dead_strokes() {
        let mut d = doc();
        d.apply("o1", Op::AddStroke(stroke("a")), "t");
        d.apply("o2", Op::AddStroke(stroke("b")), "t");
        d.apply("o3", Op::Undo, "t");
        d.apply("o4", Op::AddStroke(stroke("c")), "t");
        assert!(!d.can_redo());
        assert_eq!(d.apply("o5", Op::Redo, "t"), Outcome::Noop { revision: 4 });
        assert!(!d.strokes.contains_key("b"));
        assert_eq!(visible(&d), ["a", "c"]);
        // Undo walks back over c, then a; b is gone for good.
        d.apply("o6", Op::Undo, "t");
        d.apply("o7", Op::Undo, "t");
        assert!(visible(&d).is_empty());
        assert_eq!(d.apply("o8", Op::Undo, "t"), Outcome::Noop { revision: 6 });
    }

    #[test]
    fn duplicate_op_ids_are_acknowledged_once() {
        let mut d = doc();
        assert!(matches!(d.apply("o1", Op::AddStroke(stroke("a")), "t"), Outcome::Applied { revision: 1, .. }));
        // A resent op after reconnect, even with different content, does not apply again.
        assert_eq!(d.apply("o1", Op::AddStroke(stroke("a")), "t"), Outcome::Noop { revision: 1 });
        assert!(matches!(d.apply("u1", Op::Undo, "t"), Outcome::Applied { revision: 2, .. }));
        assert_eq!(d.apply("u1", Op::Undo, "t"), Outcome::Noop { revision: 2 });
        assert_eq!(visible(&d), Vec::<String>::new());
        assert!(d.can_redo());
    }

    #[test]
    fn erasing_strokes_already_gone_is_a_noop_without_history() {
        let mut d = doc();
        d.apply("o1", Op::AddStroke(stroke("a")), "t");
        d.apply("o2", Op::Erase(vec!["a".into()]), "t");
        assert_eq!(d.apply("o3", Op::Erase(vec!["a".into()]), "t"), Outcome::Noop { revision: 2 });
        assert_eq!(d.history.len(), 2);
    }

    #[test]
    fn rejects_invalid_strokes() {
        let mut d = doc();
        let cases: Vec<(Stroke, &str)> = vec![
            (Stroke { points: vec![], ..stroke("a") }, "invalid point count"),
            (Stroke { points: vec![[f32::NAN, 0.0, 1.0]], ..stroke("a") }, "non-finite point"),
            (Stroke { points: vec![[201.0, 0.0, 1.0]], ..stroke("a") }, "point out of range"),
            (Stroke { points: vec![[1.0, 0.0, 1.5]], ..stroke("a") }, "point out of range"),
            (Stroke { color: "red".into(), ..stroke("a") }, "invalid color"),
            (Stroke { width: 0.0, ..stroke("a") }, "invalid width"),
            (Stroke { id: "bad id".into(), ..stroke("a") }, "invalid stroke id"),
        ];
        for (s, reason) in cases {
            assert_eq!(d.apply("o", Op::AddStroke(s), "t"), Outcome::Rejected(reason.into()));
        }
        // Rejected ops are not remembered, and a point just past the image edge is accepted.
        let edge = Stroke { points: vec![[199.0, -49.0, 1.0]], ..stroke("a") };
        assert!(matches!(d.apply("o", Op::AddStroke(edge), "t"), Outcome::Applied { .. }));
        assert_eq!(d.apply("o2", Op::AddStroke(stroke("a")), "t"), Outcome::Rejected("duplicate stroke id".into()));
    }

    #[test]
    fn closed_documents_reject_new_ops() {
        let mut d = doc();
        assert_eq!(d.apply("c1", Op::Close, "now"), Outcome::Closed);
        assert_eq!(d.apply("c1", Op::Close, "now"), Outcome::Noop { revision: 0 });
        assert_eq!(d.apply("o1", Op::AddStroke(stroke("a")), "t"), Outcome::Rejected("document is closed".into()));
    }
}
