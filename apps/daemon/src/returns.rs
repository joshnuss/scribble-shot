//! Durable annotation completion, with a private capability and immutable PNG.
//! Host adapters bind the capability to the actual originating conversation.
use std::{sync::Arc, time::Duration};

use axum::{
    Json,
    extract::{Path, Query, State},
    http::{HeaderMap, StatusCode, header},
    response::{IntoResponse, Response},
};
use serde::{Deserialize, Serialize};

use crate::{
    config,
    model::Document,
    os,
    protocol::ServerMsg,
    render,
    server::{AppState, Error},
    store::Store,
};

const TOKEN_HEADER: &str = "x-scribbleshot-return-token";
const ID_HEADER: &str = "x-scribbleshot-return-request-id";

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ReturnTarget {
    pub host: String,
    pub conversation_id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Completion {
    pub revision: u64,
    pub image_sha256: String,
    pub delivered: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ReturnRequest {
    pub request_id: String,
    pub token_hash: String,
    pub target: Option<ReturnTarget>,
    pub completion: Option<Completion>,
}

/// Safe to include in tablet snapshots. Never include the token or target.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ReturnStatus {
    pub request_id: String,
    pub status: String,
    #[serde(default)]
    pub destination_bound: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub revision: Option<u64>,
}

impl ReturnRequest {
    pub fn from_headers(headers: &HeaderMap) -> Result<Option<Self>, Error> {
        let id = headers.get(ID_HEADER).and_then(|v| v.to_str().ok());
        let token = headers.get(TOKEN_HEADER).and_then(|v| v.to_str().ok());
        if id.is_none() && token.is_none() {
            return Ok(None);
        }
        let valid =
            |s: &str, len| s.len() == len && s.bytes().all(|c| c.is_ascii_digit() || (b'a'..=b'f').contains(&c));
        match (id, token) {
            (Some(id), Some(token)) if valid(id, 32) && valid(token, 64) => Ok(Some(Self {
                request_id: id.into(),
                token_hash: config::sha256_hex(token.as_bytes()),
                target: None,
                completion: None,
            })),
            _ => Err((StatusCode::BAD_REQUEST, "invalid return capability".into())),
        }
    }

    pub fn status(&self) -> ReturnStatus {
        ReturnStatus {
            request_id: self.request_id.clone(),
            destination_bound: self.target.is_some(),
            status: match &self.completion {
                None => "editing",
                Some(c) if c.delivered => "delivered",
                Some(_) => "pending",
            }
            .into(),
            revision: self.completion.as_ref().map(|c| c.revision),
        }
    }
}

fn owned<'a>(store: &'a Store, headers: &HeaderMap, request_id: &str) -> Result<&'a Document, Error> {
    let token = headers.get(TOKEN_HEADER).and_then(|v| v.to_str().ok()).unwrap_or_default();
    let hash = config::sha256_hex(token.as_bytes());
    store
        .docs
        .values()
        .find(|d| d.annotation_return.as_ref().is_some_and(|r| r.request_id == request_id && r.token_hash == hash))
        .ok_or((StatusCode::NOT_FOUND, "return request unavailable".into()))
}

fn save(s: &AppState, store: &mut Store, doc: Document) -> Result<(), Error> {
    config::write_private(
        &s.paths.docs_dir().join(&doc.summary.id).join("doc.json"),
        &serde_json::to_vec(&doc).unwrap(),
    )
    .map_err(|_| (StatusCode::INTERNAL_SERVER_ERROR, "could not save return state".into()))?;
    store.docs.insert(doc.summary.id.clone(), doc);
    s.return_changed.notify_waiters();
    Ok(())
}

fn response(doc: &Document) -> serde_json::Value {
    let r = doc.annotation_return.as_ref().unwrap();
    let mut value = serde_json::to_value(r.status()).unwrap();
    value["docId"] = doc.summary.id.clone().into();
    if let Some(target) = &r.target {
        value["target"] = serde_json::to_value(target).unwrap();
    }
    if let Some(c) = &r.completion {
        value["imageSha256"] = c.image_sha256.clone().into();
    }
    value
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PollQuery {
    wait_ms: Option<u64>,
}

pub async fn poll(
    State(s): State<Arc<AppState>>,
    h: HeaderMap,
    Path(id): Path<String>,
    Query(q): Query<PollQuery>,
) -> Result<Json<serde_json::Value>, Error> {
    s.authorize(&h, true)?;
    let deadline = tokio::time::Instant::now() + Duration::from_millis(q.wait_ms.unwrap_or(0).min(25_000));
    loop {
        let changed = s.return_changed.notified();
        tokio::pin!(changed);
        changed.as_mut().enable();
        {
            let store = s.store.lock().unwrap();
            let doc = owned(&store, &h, &id)?;
            if doc.annotation_return.as_ref().unwrap().completion.is_some() || tokio::time::Instant::now() >= deadline {
                return Ok(Json(response(doc)));
            }
        }
        let _ = tokio::time::timeout_at(deadline, changed).await;
    }
}

pub async fn bind(
    State(s): State<Arc<AppState>>,
    h: HeaderMap,
    Path(id): Path<String>,
    Json(target): Json<ReturnTarget>,
) -> Result<Json<serde_json::Value>, Error> {
    s.authorize(&h, true)?;
    if !["amp", "codex", "claude"].contains(&target.host.as_str())
        || target.conversation_id.is_empty()
        || target.conversation_id.len() > 200
        || target.conversation_id.chars().any(char::is_control)
    {
        return Err((StatusCode::BAD_REQUEST, "invalid return target".into()));
    }
    let mut store = s.store.lock().unwrap();
    let mut doc = owned(&store, &h, &id)?.clone();
    let request = doc.annotation_return.as_mut().unwrap();
    if request.target.as_ref().is_some_and(|old| old != &target) {
        return Err((StatusCode::CONFLICT, "return target is already bound".into()));
    }
    let newly_bound = request.target.is_none();
    request.target = Some(target);
    let result = response(&doc);
    let snapshot = doc.snapshot();
    let closed = doc.closed;
    save(&s, &mut store, doc)?;
    if newly_bound && !closed {
        s.broadcast(&ServerMsg::DocSnapshot { document: snapshot }, None);
    }
    Ok(Json(result))
}

pub async fn image(State(s): State<Arc<AppState>>, h: HeaderMap, Path(id): Path<String>) -> Result<Response, Error> {
    s.authorize(&h, true)?;
    let path = {
        let store = s.store.lock().unwrap();
        let doc = owned(&store, &h, &id)?;
        if doc.annotation_return.as_ref().unwrap().completion.is_none() {
            return Err((StatusCode::CONFLICT, "annotation is not returned yet".into()));
        }
        s.paths.docs_dir().join(&doc.summary.id).join("returned.png")
    };
    let bytes = tokio::fs::read(path)
        .await
        .map_err(|_| (StatusCode::INTERNAL_SERVER_ERROR, "returned image unavailable".into()))?;
    Ok(([(header::CONTENT_TYPE, "image/png"), (header::CACHE_CONTROL, "no-store")], bytes).into_response())
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Acknowledgement {
    #[serde(flatten)]
    target: ReturnTarget,
    image_sha256: String,
}

pub async fn acknowledge(
    State(s): State<Arc<AppState>>,
    h: HeaderMap,
    Path(id): Path<String>,
    Json(ack): Json<Acknowledgement>,
) -> Result<Json<serde_json::Value>, Error> {
    s.authorize(&h, true)?;
    let mut store = s.store.lock().unwrap();
    let mut doc = owned(&store, &h, &id)?.clone();
    let request = doc.annotation_return.as_mut().unwrap();
    if request.target.as_ref() != Some(&ack.target) {
        return Err((StatusCode::CONFLICT, "acknowledgement is not from the bound target".into()));
    }
    let completion =
        request.completion.as_mut().ok_or((StatusCode::CONFLICT, "annotation is not returned yet".into()))?;
    if completion.image_sha256 != ack.image_sha256 {
        return Err((StatusCode::CONFLICT, "acknowledgement does not match the returned image".into()));
    }
    completion.delivered = true;
    let result = response(&doc);
    let snapshot = doc.snapshot();
    let closed = doc.closed;
    save(&s, &mut store, doc)?;
    if !closed {
        s.broadcast(&ServerMsg::DocSnapshot { document: snapshot }, None);
    }
    Ok(Json(result))
}

#[derive(Deserialize)]
pub struct CompleteRequest {
    revision: u64,
}

pub async fn complete(
    State(s): State<Arc<AppState>>,
    h: HeaderMap,
    Path(id): Path<String>,
    Json(request): Json<CompleteRequest>,
) -> Result<Json<serde_json::Value>, Error> {
    s.authorize(&h, false)?;
    tokio::task::spawn_blocking(move || {
        // The lock lives inside the worker: cancellation of an HTTP request
        // must not allow another worker to write the same snapshot concurrently.
        let _return = s.return_lock.lock().unwrap();
        let doc = {
            let store = s.store.lock().unwrap();
            let doc =
                store.docs.get(&id).filter(|d| !d.closed).ok_or((StatusCode::NOT_FOUND, "unknown document".into()))?;
            if doc.annotation_return.is_none() {
                return Err((StatusCode::CONFLICT, "this image has no originating assistant request".into()));
            }
            doc.clone()
        };
        let path = s.paths.docs_dir().join(&id).join("returned.png");
        let png = if doc.annotation_return.as_ref().unwrap().completion.is_some() {
            std::fs::read(&path)
                .map_err(|_| (StatusCode::INTERNAL_SERVER_ERROR, "returned image unavailable".into()))?
        } else {
            if doc.summary.revision != request.revision {
                return Err((StatusCode::CONFLICT, "image changed; sync edits before returning".into()));
            }
            let original = std::fs::read(s.paths.docs_dir().join(&id).join("image.png"))
                .map_err(|_| (StatusCode::INTERNAL_SERVER_ERROR, "original image unavailable".into()))?;
            let png = render::export_png(&original, &doc.visible_strokes())
                .map_err(|_| (StatusCode::INTERNAL_SERVER_ERROR, "could not render annotations".into()))?;
            let mut store = s.store.lock().unwrap();
            // Keep a concurrent bind, and never silently omit concurrent edits.
            let mut current = store.docs.get(&id).unwrap().clone();
            if current.closed || current.summary.revision != request.revision {
                return Err((StatusCode::CONFLICT, "image changed; sync edits before returning".into()));
            }
            config::write_private(&path, &png)
                .map_err(|_| (StatusCode::INTERNAL_SERVER_ERROR, "could not save returned image".into()))?;
            current.annotation_return.as_mut().unwrap().completion = Some(Completion {
                revision: request.revision,
                image_sha256: config::sha256_hex(&png),
                delivered: false,
            });
            let snapshot = current.snapshot();
            save(&s, &mut store, current)?;
            s.broadcast(&ServerMsg::DocSnapshot { document: snapshot }, None);
            png
        };
        let clipboard = os::clipboard_write_png(&png);
        let store = s.store.lock().unwrap();
        let mut result = serde_json::to_value(store.docs[&id].annotation_return.as_ref().unwrap().status()).unwrap();
        result["clipboardCopied"] = clipboard.is_ok().into();
        if clipboard.is_err() {
            result["clipboardError"] = "Could not copy the returned image to the desktop clipboard".into();
        }
        Ok(Json(result))
    })
    .await
    .map_err(|_| (StatusCode::INTERNAL_SERVER_ERROR, "return worker failed".into()))?
}
