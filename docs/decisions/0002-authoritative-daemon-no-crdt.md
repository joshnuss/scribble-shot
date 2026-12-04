# ADR 0002: Authoritative daemon with op IDs, no CRDT

Status: accepted (2026-12-04).

## Context

Two devices edit the same documents, one user at a time in practice, with brief overlaps (drawing on the
tablet while pressing undo on the desktop). Connections drop and devices restart.

## Decision

The daemon is the single authority. Clients send ops with client-generated `opId`s; the daemon applies them
in arrival order, assigns revisions and z-order (`seq`), and broadcasts deltas. Clients render their own
pending ops optimistically and resend them after reconnecting; the daemon de-duplicates by `opId`.

Strokes are immutable and independent, so ops never conflict: an erase of an already removed stroke is a
no-op, and a stroke drawn offline is simply appended when it arrives. Undo/redo use one shared linear history
on the daemon and are not queued offline.

## Why not a CRDT or OT

Both solve concurrent edits to the same object without a central authority. We always have an authority
(the desktop that holds the image), and our objects are never edited after creation. A CRDT would add a
library, tombstone growth, and harder-to-explain undo semantics with no requirement that needs them.

## Consequences

- The tablet cannot edit when the desktop is unreachable beyond queuing strokes and erases locally.
- Applied op IDs are stored per document (bounded by the document's op count) so de-duplication survives a
  daemon restart.
