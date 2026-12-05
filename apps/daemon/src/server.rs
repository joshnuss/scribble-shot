//! One authority: apply, persist, and broadcast under the same lock.
use std::{collections::{HashMap, HashSet}, sync::{Arc, Mutex}, time::{Duration, Instant}};
use axum::{Router, Json, body::Bytes, extract::{State, Path, Query, DefaultBodyLimit, WebSocketUpgrade, ws::{Message, WebSocket}}, http::{HeaderMap, StatusCode, header}, response::{Response, IntoResponse}, routing::{get, post}};
use futures_util::{SinkExt, StreamExt};
use serde::Deserialize;
use tokio::sync::{mpsc, Notify};
use crate::{config::{self, Config, Paths, Device}, model::{Op, Outcome}, protocol::{ClientMsg, ServerMsg, DocSummary, PROTOCOL_VERSION, valid_id, parse_color}, store::{Store, normalize_image, MAX_UPLOAD_BYTES}, os, render};

pub(crate) type Error = (StatusCode, String);
struct Peer { client_id: String, device_name: String, device_id: Option<String>, tx: mpsc::Sender<String> }
struct Pairing { code: String, expires: Instant, failures: u8 }
pub struct AppState {
    pub paths: Paths,
    pub local_token: String,
    pub server_id: String,
    pub store: Mutex<Store>,
    peers: Mutex<HashMap<String, Peer>>,
    devices: Mutex<Vec<Device>>,
    pairing: Mutex<Option<Pairing>>,
    opened: Mutex<HashMap<String, HashSet<String>>>,
    delivery_changed: Notify,
    pub(crate) return_changed: Notify,
    pub(crate) return_lock: Mutex<()>,
}
impl AppState {
    pub fn new(paths: Paths, config: Config) -> std::io::Result<Arc<Self>> {
        let mut store = Store::load(paths.clone());
        for dir in store.expire(config.retention_days) { std::fs::remove_dir_all(dir)?; }
        Ok(Arc::new(Self {
            local_token: config::local_token(&paths)?, server_id: config::server_id(&paths)?,
            devices: Mutex::new(config::load_devices(&paths)), paths,
            store: Mutex::new(store), peers: Mutex::new(HashMap::new()), pairing: Mutex::new(None),
            opened: Mutex::new(HashMap::new()), delivery_changed: Notify::new(),
            return_changed: Notify::new(), return_lock: Mutex::new(()),
        }))
    }
    pub(crate) fn authorize(&self, headers: &HeaderMap, local: bool) -> Result<(), Error> {
        let token = headers.get(header::AUTHORIZATION).and_then(|s| s.to_str().ok()).and_then(|s| s.strip_prefix("Bearer "));
        if token == Some(&self.local_token) { return Ok(()); }
        if let Some(token) = token {
            let hash = config::sha256_hex(token.as_bytes());
            if self.devices.lock().unwrap().iter().any(|d| d.token_sha256 == hash) {
                return if local { Err((StatusCode::FORBIDDEN, "desktop only".into())) } else { Ok(()) };
            }
        }
        Err((StatusCode::UNAUTHORIZED, "invalid or missing token".into()))
    }
    pub(crate) fn broadcast(&self, msg: &ServerMsg, except: Option<&str>) {
        let text = serde_json::to_string(msg).unwrap();
        self.peers.lock().unwrap().retain(|id, peer| Some(id.as_str()) == except || peer.tx.try_send(text.clone()).is_ok());
        self.delivery_changed.notify_waiters();
    }
    fn send(&self, conn: &str, msg: ServerMsg) {
        let mut peers = self.peers.lock().unwrap();
        if peers.get(conn).is_some_and(|p| p.tx.try_send(serde_json::to_string(&msg).unwrap()).is_err()) {
            peers.remove(conn);
            self.delivery_changed.notify_waiters();
        }
    }
    pub fn add_document(&self, title: &str, bytes: &[u8]) -> Result<DocSummary, String> {
        self.add_document_with_origin(title, bytes, None, None)
    }
    fn add_document_with_origin(&self, title: &str, bytes: &[u8], origin: Option<String>, annotation_return: Option<crate::returns::ReturnRequest>) -> Result<DocSummary, String> {
        let (png, w, h) = normalize_image(bytes)?;
        let mut store = self.store.lock().unwrap();
        let doc = store.create(title, &png, w, h, annotation_return).map_err(|e| e.to_string())?.snapshot();
        if origin.as_deref() == Some("mcp") {
            self.opened.lock().unwrap().insert(doc.summary.id.clone(), HashSet::new());
        }
        self.broadcast(&ServerMsg::DocAdded { document: doc.clone(), origin }, None);
        tracing::info!(doc = %doc.summary.id, "document opened");
        Ok(doc.summary)
    }
    fn apply(&self, conn: &str, client: &str, doc_id: String, op_id: String, op: Op) {
        let mut store = self.store.lock().unwrap();
        let Some(existing) = store.docs.get(&doc_id) else {
            self.send(conn, ServerMsg::Rejected { doc_id, op_id, reason: "unknown document".into() }); return;
        };
        let mut next = existing.clone();
        let outcome = next.apply(&op_id, op, &config::now_rfc3339());
        if !matches!(outcome, Outcome::Rejected(_)) {
            // Acknowledgments only follow durable writes. Failure leaves the old state intact.
            let path = self.paths.docs_dir().join(&doc_id).join("doc.json");
            if let Err(e) = config::write_private(&path, &serde_json::to_vec(&next).unwrap()) {
                self.send(conn, ServerMsg::Rejected { doc_id, op_id, reason: format!("save failed: {e}") }); return;
            }
            store.docs.insert(doc_id.clone(), next);
        }
        match outcome {
            Outcome::Applied { revision, add, remove, can_undo, can_redo } => self.broadcast(&ServerMsg::Applied { doc_id, op_id, client_id: client.into(), revision, add, remove, can_undo, can_redo }, None),
            Outcome::Noop { revision } => self.send(conn, ServerMsg::Ack { doc_id, op_id, revision }),
            Outcome::Rejected(reason) => self.send(conn, ServerMsg::Rejected { doc_id, op_id, reason }),
            Outcome::Closed => {
                self.send(conn, ServerMsg::Ack { revision: store.docs[&doc_id].summary.revision, doc_id: doc_id.clone(), op_id });
                self.broadcast(&ServerMsg::DocClosed { doc_id }, None);
            }
        }
    }
}

pub fn router(s: Arc<AppState>) -> Router {
    Router::new()
        .route("/v1/health", get(|| async { Json(serde_json::json!({"ok":true,"protocol":1})) }))
        .route("/v1/pairing-codes", post(pairing_code))
        .route("/v1/pair", post(pair))
        .route("/v1/status", get(status))
        .route("/v1/docs", get(list).post(upload))
        .route("/v1/docs/from-clipboard", post(paste))
        .route("/v1/capture", post(capture))
        .route("/v1/docs/{id}/image", get(image))
        .route("/v1/docs/{id}/delivery", get(delivery))
        .route("/v1/docs/{id}/export.png", get(export_image))
        .route("/v1/docs/{id}/return", post(crate::returns::complete))
        .route("/v1/returns/{id}", get(crate::returns::poll))
        .route("/v1/returns/{id}/bind", post(crate::returns::bind))
        .route("/v1/returns/{id}/image.png", get(crate::returns::image))
        .route("/v1/returns/{id}/ack", post(crate::returns::acknowledge))
        .route("/v1/ws", get(ws))
        .layer(DefaultBodyLimit::max(MAX_UPLOAD_BYTES)).with_state(s)
}
async fn status(State(s): State<Arc<AppState>>, h: HeaderMap) -> Result<Json<serde_json::Value>, Error> {
    s.authorize(&h, true)?;
    let clients: Vec<_> = s.peers.lock().unwrap().values().map(|p| serde_json::json!({"clientId":p.client_id,"deviceName":p.device_name})).collect();
    Ok(Json(serde_json::json!({"clients":clients})))
}
async fn pairing_code(State(s): State<Arc<AppState>>, h: HeaderMap) -> Result<Json<serde_json::Value>, Error> {
    s.authorize(&h, true)?;
    let code = format!("{:06}", rand::random::<u32>() % 1_000_000);
    *s.pairing.lock().unwrap() = Some(Pairing { code: code.clone(), expires: Instant::now()+Duration::from_secs(300), failures: 0 });
    Ok(Json(serde_json::json!({"code":code,"expiresInSeconds":300})))
}
#[derive(Deserialize)]
#[serde(rename_all="camelCase")]
struct PairRequest { code: String, device_name: String }
async fn pair(State(s): State<Arc<AppState>>, Json(req): Json<PairRequest>) -> Result<Json<serde_json::Value>, Error> {
    let mut pairing = s.pairing.lock().unwrap();
    let invalid = || (StatusCode::UNAUTHORIZED, "invalid or expired pairing code".into());
    let Some(p) = pairing.as_mut() else { return Err(invalid()); };
    if p.expires <= Instant::now() { *pairing = None; return Err(invalid()); }
    if p.code != req.code {
        p.failures += 1;
        if p.failures >= 5 { *pairing = None; }
        return Err(invalid());
    }
    let token = config::random_hex(32);
    let device = Device { device_id: config::random_hex(8), name: req.device_name.chars().take(100).collect(), token_sha256: config::sha256_hex(token.as_bytes()), created_at: config::now_rfc3339() };
    let mut devices = s.devices.lock().unwrap();
    let mut next = devices.clone(); next.push(device.clone());
    config::save_devices(&s.paths, &next).map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR,e.to_string()))?;
    *devices = next; *pairing = None;
    Ok(Json(serde_json::json!({"token":token,"deviceId":device.device_id,"serverId":s.server_id})))
}
async fn list(State(s): State<Arc<AppState>>, h: HeaderMap) -> Result<Json<Vec<DocSummary>>, Error> {
    s.authorize(&h, false)?;
    Ok(Json(s.store.lock().unwrap().open_docs().iter().map(|d| d.summary.clone()).collect()))
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DeliveryQuery { device_id: Option<String>, wait_ms: Option<u64> }
async fn delivery(State(s): State<Arc<AppState>>, h: HeaderMap, Path(id): Path<String>, Query(q): Query<DeliveryQuery>) -> Result<Json<serde_json::Value>, Error> {
    s.authorize(&h, true)?;
    let device_id = {
        let devices = s.devices.lock().unwrap();
        match q.device_id {
            Some(id) if devices.iter().any(|d| d.device_id == id) => id,
            Some(_) => return Ok(Json(serde_json::json!({"status":"unknown","reason":"unknown_device"}))),
            None if devices.is_empty() => return Ok(Json(serde_json::json!({"status":"offline","reason":"no_paired_device"}))),
            None if devices.len() == 1 => devices[0].device_id.clone(),
            None => return Ok(Json(serde_json::json!({"status":"unknown","reason":"multiple_paired_devices"}))),
        }
    };
    let deadline = tokio::time::Instant::now() + Duration::from_millis(q.wait_ms.unwrap_or(10_000).min(30_000));
    loop {
        // Register before checking state, so an acknowledgement/disconnect cannot be lost.
        let changed = s.delivery_changed.notified();
        tokio::pin!(changed);
        changed.as_mut().enable();
        let status = {
            let store = s.store.lock().unwrap();
            let opened = s.opened.lock().unwrap();
            if !store.docs.get(&id).is_some_and(|d| !d.closed) || !opened.contains_key(&id) {
                Some("unknown")
            } else if opened[&id].contains(&device_id) {
                Some("opened")
            } else if !s.peers.lock().unwrap().values().any(|p| p.device_id.as_ref() == Some(&device_id)) {
                Some("offline")
            } else if tokio::time::Instant::now() >= deadline {
                Some("timeout")
            } else {
                None
            }
        };
        if let Some(status) = status {
            return Ok(Json(serde_json::json!({"status":status,"deviceId":device_id})));
        }
        let _ = tokio::time::timeout_at(deadline, changed).await;
    }
}
#[derive(Deserialize)]
struct Title { title: Option<String>, origin: Option<String> }
async fn open(s: Arc<AppState>, title: String, bytes: Vec<u8>, origin: Option<String>, annotation_return: Option<crate::returns::ReturnRequest>) -> Result<Response, Error> {
    let request_id = annotation_return.as_ref().map(|r| r.request_id.clone());
    let doc = tokio::task::spawn_blocking(move || s.add_document_with_origin(&title, &bytes, origin, annotation_return)).await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .map_err(|e| (StatusCode::BAD_REQUEST, e))?;
    let mut value = serde_json::to_value(doc).unwrap();
    if let Some(id) = request_id { value["returnRequestId"] = id.into(); }
    Ok((StatusCode::CREATED, Json(value)).into_response())
}
async fn upload(State(s): State<Arc<AppState>>, h: HeaderMap, Query(q): Query<Title>, bytes: Bytes) -> Result<Response, Error> {
    s.authorize(&h, false)?;
    let annotation_return = crate::returns::ReturnRequest::from_headers(&h)?;
    if annotation_return.is_some() { s.authorize(&h, true)?; }
    open(s, q.title.unwrap_or_else(|| "Image".into()), bytes.to_vec(), q.origin, annotation_return).await
}
async fn paste(State(s): State<Arc<AppState>>, h: HeaderMap) -> Result<Response, Error> {
    s.authorize(&h, true)?;
    let bytes = tokio::task::spawn_blocking(os::clipboard_read_image).await.unwrap().map_err(|e| (StatusCode::BAD_REQUEST,e))?;
    open(s, "Pasted image".into(), bytes, None, None).await
}
#[derive(Deserialize)]
struct Capture { mode: String, #[serde(default)] delay: u64, #[serde(default)] pointer: bool, origin: Option<String> }
async fn capture(State(s): State<Arc<AppState>>, h: HeaderMap, Query(q): Query<Capture>) -> Result<Response, Error> {
    s.authorize(&h, true)?;
    let annotation_return = crate::returns::ReturnRequest::from_headers(&h)?;
    let mode = q.mode.parse().map_err(|e| (StatusCode::BAD_REQUEST, e))?;
    let bytes = tokio::task::spawn_blocking(move || os::capture(mode, q.delay, q.pointer)).await.unwrap().map_err(|e| (StatusCode::BAD_REQUEST,e))?;
    open(s, "Screenshot".into(), bytes, q.origin, annotation_return).await
}
async fn image(State(s): State<Arc<AppState>>, h: HeaderMap, Path(id): Path<String>) -> Result<Response, Error> {
    s.authorize(&h, false)?;
    let path = {
        let store = s.store.lock().unwrap();
        if !store.docs.contains_key(&id) { return Err((StatusCode::NOT_FOUND,"unknown document".into())); }
        store.image_path(&id)
    };
    let bytes = tokio::fs::read(path).await.map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR,e.to_string()))?;
    Ok(([(header::CONTENT_TYPE,"image/png")], bytes).into_response())
}
pub async fn export(s: &Arc<AppState>, id: &str) -> Result<Vec<u8>, String> {
    let (path, strokes) = {
        let store = s.store.lock().unwrap();
        let doc = store.docs.get(id).ok_or("unknown document")?;
        (store.image_path(id),doc.visible_strokes())
    };
    tokio::task::spawn_blocking(move || {
        let png = std::fs::read(path).map_err(|e| e.to_string())?;
        render::export_png(&png, &strokes)
    }).await.map_err(|e| e.to_string())?
}
async fn export_image(State(s): State<Arc<AppState>>, h: HeaderMap, Path(id): Path<String>) -> Result<Response, Error> {
    s.authorize(&h,false)?;
    let bytes = export(&s,&id).await.map_err(|e| (StatusCode::BAD_REQUEST,e))?;
    Ok(([(header::CONTENT_TYPE,"image/png")],bytes).into_response())
}
async fn ws(State(s): State<Arc<AppState>>, h: HeaderMap, ws: WebSocketUpgrade) -> Result<Response, Error> {
    s.authorize(&h,false)?;
    // Identity comes from pairing authentication, never from the caller's hello labels.
    let hash = h.get(header::AUTHORIZATION).and_then(|v| v.to_str().ok())
        .and_then(|v| v.strip_prefix("Bearer ")).map(|token| config::sha256_hex(token.as_bytes()));
    let device_id = s.devices.lock().unwrap().iter().find(|d| Some(&d.token_sha256) == hash.as_ref()).map(|d| d.device_id.clone());
    Ok(ws.max_message_size(1<<20).on_upgrade(move |socket| connection(s,socket,device_id)))
}
async fn connection(s: Arc<AppState>, mut socket: WebSocket, device_id: Option<String>) {
    let Some(Ok(Message::Text(t))) = tokio::time::timeout(Duration::from_secs(10),socket.recv()).await.ok().flatten() else { return; };
    let Ok(ClientMsg::Hello { protocol, client_id, device_name }) = serde_json::from_str(&t) else { return; };
    if protocol != PROTOCOL_VERSION || !valid_id(&client_id) { return; }
    let conn = config::random_hex(8);
    let (tx, mut rx) = mpsc::channel(256);
    {
        let store = s.store.lock().unwrap();
        let msg = ServerMsg::Welcome { protocol, client_id: client_id.clone(), server_id: s.server_id.clone(), documents: store.open_docs().iter().map(|d| d.snapshot()).collect() };
        tx.try_send(serde_json::to_string(&msg).unwrap()).unwrap();
        s.peers.lock().unwrap().insert(conn.clone(), Peer { client_id: client_id.clone(), device_name: device_name.unwrap_or_default(), device_id, tx });
        s.delivery_changed.notify_waiters();
    }
    let (mut sink, mut stream) = socket.split();
    let mut tick = tokio::time::interval(Duration::from_secs(30));
    let mut seen = Instant::now();
    loop {
        tokio::select! {
            incoming = stream.next() => match incoming {
                Some(Ok(Message::Text(t))) => {
                    seen = Instant::now();
                    match serde_json::from_str(&t) {
                        Ok(msg) => {
                            let (s, conn, client_id) = (s.clone(),conn.clone(),client_id.clone());
                            // Disk writes stay off the async executor, and per-connection order is preserved.
                            if tokio::task::spawn_blocking(move || handle(&s,&conn,&client_id,msg)).await.is_err() { break; }
                        }
                        Err(_) => s.send(&conn, ServerMsg::Error { message: "invalid message".into() }),
                    }
                }
                Some(Ok(Message::Ping(data))) => { seen = Instant::now(); if sink.send(Message::Pong(data)).await.is_err() { break; } }
                Some(Ok(Message::Pong(_))) => seen = Instant::now(),
                Some(Ok(Message::Binary(_))) => {},
                _ => break,
            },
            outgoing = rx.recv() => match outgoing {
                Some(text) => if !matches!(tokio::time::timeout(Duration::from_secs(10),sink.send(Message::Text(text.into()))).await, Ok(Ok(()))) { break; },
                None => break,
            },
            _ = tick.tick() => {
                if seen.elapsed() > Duration::from_secs(75) || sink.send(Message::Ping(Bytes::new())).await.is_err() { break; }
            }
        }
    }
    s.peers.lock().unwrap().remove(&conn);
    s.broadcast(&ServerMsg::PeerLeft { client_id },None);
}
fn handle(s: &Arc<AppState>, conn: &str, client: &str, msg: ClientMsg) {
    match msg {
        ClientMsg::DocOpened { doc_id } => {
            let device_id = s.peers.lock().unwrap().get(conn).and_then(|p| p.device_id.clone());
            if let Some(device_id) = device_id
                && let Some(opened) = s.opened.lock().unwrap().get_mut(&doc_id) {
                    opened.insert(device_id);
                    s.delivery_changed.notify_waiters();
                }
        }
        ClientMsg::AddStroke { doc_id, op_id, stroke } => s.apply(conn,client,doc_id,op_id,Op::AddStroke(stroke)),
        ClientMsg::Erase { doc_id, op_id, stroke_ids } => s.apply(conn,client,doc_id,op_id,Op::Erase(stroke_ids)),
        ClientMsg::Undo { doc_id, op_id } => s.apply(conn,client,doc_id,op_id,Op::Undo),
        ClientMsg::Redo { doc_id, op_id } => s.apply(conn,client,doc_id,op_id,Op::Redo),
        ClientMsg::CloseDoc { doc_id, op_id } => s.apply(conn,client,doc_id,op_id,Op::Close),
        ClientMsg::Sync { doc_id } => {
            let store = s.store.lock().unwrap();
            s.send(conn,match store.docs.get(&doc_id).filter(|d| !d.closed) {
                Some(d) => ServerMsg::DocSnapshot { document: d.snapshot() },
                None => ServerMsg::DocClosed { doc_id },
            });
        }
        ClientMsg::StrokePreview { doc_id, stroke_id, tool, color, width, points } => {
            let store = s.store.lock().unwrap();
            if store.docs.get(&doc_id).is_some_and(|d| !d.closed) && valid_id(&stroke_id) && parse_color(&color).is_some() && (0.5..=512.).contains(&width) && points.len() <= 10000 && points.iter().flatten().all(|x| x.is_finite() && x.abs() <= 32768.) {
                s.broadcast(&ServerMsg::StrokePreview { doc_id, stroke_id, tool, color, width, points, client_id: client.into() },Some(conn));
            }
        }
        ClientMsg::StrokePreviewCancel { doc_id, stroke_id } => s.broadcast(&ServerMsg::StrokePreviewCancel { doc_id, stroke_id, client_id: client.into() }, Some(conn)),
        ClientMsg::Cursor { doc_id, x, y, hover } => s.broadcast(&ServerMsg::Cursor { doc_id, x, y, hover, client_id: client.into() },Some(conn)),
        ClientMsg::CopyToClipboard { doc_id, request_id } => {
            let (s,conn) = (s.clone(),conn.to_string());
            tokio::runtime::Handle::current().spawn(async move {
                let result = match export(&s,&doc_id).await {
                    Ok(png) => tokio::task::spawn_blocking(move || os::clipboard_write_png(&png)).await.unwrap(),
                    Err(e) => Err(e),
                };
                s.send(&conn,ServerMsg::ClipboardResult { request_id, ok: result.is_ok(), error: result.err() });
            });
        }
        ClientMsg::Hello { .. } => s.send(conn,ServerMsg::Error { message: "already connected".into() }),
    }
}
