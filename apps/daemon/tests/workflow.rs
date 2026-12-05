//! Exercise the real HTTP/WebSocket boundary and CLI, without a display or physical tablet.
use std::{path::Path, process::Stdio, time::Duration};

use futures_util::{SinkExt, StreamExt};
use reqwest::{Client, StatusCode};
use scribbleshot::{
    config::{Config, Paths},
    server::{AppState, router},
};
use serde_json::{Value, json};
use tempfile::TempDir;
use tokio::{
    net::{TcpListener, TcpStream},
    process::Command,
    task::JoinHandle,
    time::timeout,
};
use tokio_tungstenite::{
    MaybeTlsStream, WebSocketStream, connect_async,
    tungstenite::{Message, client::IntoClientRequest},
};

type Socket = WebSocketStream<MaybeTlsStream<TcpStream>>;

struct Server {
    base: String,
    port: u16,
    token: String,
    task: JoinHandle<()>,
}

impl Server {
    async fn start(home: &Path) -> Self {
        let state =
            AppState::new(Paths { config_dir: home.join("config"), data_dir: home.join("data") }, Config::default())
                .unwrap();
        let token = state.local_token.clone();
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let task = tokio::spawn(async move {
            axum::serve(listener, router(state)).await.unwrap();
        });
        Self { base: format!("http://127.0.0.1:{port}"), port, token, task }
    }

    async fn connect(&self, client_id: &str) -> (Socket, Value) {
        let mut request = format!("ws://127.0.0.1:{}/v1/ws", self.port).into_client_request().unwrap();
        request.headers_mut().insert("Authorization", format!("Bearer {}", self.token).parse().unwrap());
        let (mut socket, _) = connect_async(request).await.unwrap();
        send(&mut socket, json!({"type":"hello","protocol":1,"clientId":client_id})).await;
        let welcome = event(&mut socket, "welcome").await;
        (socket, welcome)
    }

    async fn cli(&self, home: &Path, args: &[&str]) -> String {
        let output = timeout(
            Duration::from_secs(5),
            Command::new(env!("CARGO_BIN_EXE_scribbleshot"))
                .env("SCRIBBLESHOT_HOME", home)
                .args(["--port", &self.port.to_string()])
                .args(args)
                .output(),
        )
        .await
        .unwrap()
        .unwrap();
        assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
        String::from_utf8(output.stdout).unwrap()
    }
}

impl Drop for Server {
    fn drop(&mut self) {
        self.task.abort();
    }
}

async fn send(socket: &mut Socket, value: Value) {
    socket.send(Message::Text(value.to_string().into())).await.unwrap();
}

async fn event(socket: &mut Socket, expected: &str) -> Value {
    timeout(Duration::from_secs(5), async {
        loop {
            match socket.next().await.unwrap().unwrap() {
                Message::Text(text) => {
                    let value: Value = serde_json::from_str(&text).unwrap();
                    assert_eq!(value["type"], expected, "{value}");
                    return value;
                }
                Message::Ping(data) => socket.send(Message::Pong(data)).await.unwrap(),
                other => panic!("unexpected WebSocket frame: {other:?}"),
            }
        }
    })
    .await
    .expect("server event timed out")
}

fn original_png() -> Vec<u8> {
    let mut image = tiny_skia::Pixmap::new(64, 32).unwrap();
    image.fill(tiny_skia::Color::WHITE);
    image.encode_png().unwrap()
}

#[tokio::test]
async fn assistant_returns_are_private_immutable_and_durable_until_exact_target_acknowledges() {
    let home = TempDir::new().unwrap();
    let server = Server::start(home.path()).await;
    let http = Client::new();
    let (mut tablet, _) = server.connect("tablet").await;
    let request_id = "a".repeat(32);
    let claim = "b".repeat(64);
    let base = format!("{}/v1/returns/{request_id}", server.base);
    let owned = |method, url: String| {
        http.request(method, url).bearer_auth(&server.token).header("X-ScribbleShot-Return-Token", &claim)
    };
    let create = || {
        http.post(format!("{}/v1/docs?origin=mcp", server.base))
            .bearer_auth(&server.token)
            .header("X-ScribbleShot-Return-Request-Id", &request_id)
            .header("X-ScribbleShot-Return-Token", &claim)
            .body(original_png())
    };
    let summary: Value = create().send().await.unwrap().error_for_status().unwrap().json().await.unwrap();
    assert_eq!(summary["returnRequestId"], request_id);
    let id = summary["id"].as_str().unwrap();
    let added = event(&mut tablet, "doc_added").await;
    assert_eq!(added["document"]["annotationReturn"], json!({"requestId":request_id,"status":"editing","destinationBound":false}));
    assert!(!added.to_string().contains(&claim));
    assert!(!added.to_string().contains("tokenHash"));
    assert_eq!(create().send().await.unwrap().status(), StatusCode::BAD_REQUEST);
    assert_eq!(http.get(&base).send().await.unwrap().status(), StatusCode::UNAUTHORIZED);
    assert_eq!(http.get(&base).bearer_auth(&server.token).send().await.unwrap().status(), StatusCode::NOT_FOUND);
    assert_eq!(
        owned(reqwest::Method::GET, format!("{}/v1/returns/{}", server.base, "c".repeat(32)))
            .send()
            .await
            .unwrap()
            .status(),
        StatusCode::NOT_FOUND
    );
    let target = json!({"host":"amp","conversationId":"original-thread"});
    for _ in 0..2 {
        assert_eq!(
            owned(reqwest::Method::POST, format!("{base}/bind")).json(&target).send().await.unwrap().status(),
            StatusCode::OK
        );
    }
    let bound = event(&mut tablet, "doc_snapshot").await;
    assert_eq!(bound["document"]["annotationReturn"]["destinationBound"], true);
    assert!(!bound.to_string().contains("original-thread"));
    assert_eq!(
        owned(reqwest::Method::POST, format!("{base}/bind"))
            .json(&json!({"host":"amp","conversationId":"other-thread"}))
            .send()
            .await
            .unwrap()
            .status(),
        StatusCode::CONFLICT
    );
    assert_eq!(
        owned(reqwest::Method::GET, format!("{base}/image.png")).send().await.unwrap().status(),
        StatusCode::CONFLICT
    );
    send(
        &mut tablet,
        json!({"type":"add_stroke","docId":id,"opId":"annotate",
        "stroke":{"id":"red","tool":"pen","color":"#FF0000FF","width":6,"points":[[11,9,1],[39,22,1]]}}),
    )
    .await;
    event(&mut tablet, "applied").await;
    let complete = || http.post(format!("{}/v1/docs/{id}/return", server.base)).bearer_auth(&server.token);
    assert_eq!(complete().json(&json!({"revision":0})).send().await.unwrap().status(), StatusCode::CONFLICT);
    let expected = http
        .get(format!("{}/v1/docs/{id}/export.png", server.base))
        .bearer_auth(&server.token)
        .send()
        .await
        .unwrap()
        .bytes()
        .await
        .unwrap();
    let result: Value =
        complete().json(&json!({"revision":1})).send().await.unwrap().error_for_status().unwrap().json().await.unwrap();
    assert_eq!(result["status"], "pending");
    assert_eq!(result["revision"], 1);
    assert!(result["clipboardCopied"].is_boolean());
    let snapshot = event(&mut tablet, "doc_snapshot").await;
    assert_eq!(snapshot["document"]["annotationReturn"]["status"], "pending");
    assert!(!snapshot.to_string().contains("original-thread"));
    let bytes = owned(reqwest::Method::GET, format!("{base}/image.png")).send().await.unwrap().bytes().await.unwrap();
    assert_eq!(bytes, expected);
    let rendered = image::load_from_memory(&bytes).unwrap().into_rgba8();
    assert_eq!(rendered.get_pixel(11, 9).0, [255, 0, 0, 255]);
    assert_eq!(rendered.get_pixel(60, 2).0, [255, 255, 255, 255]);
    // Further editing and repeated taps cannot replace the human's completion snapshot.
    send(&mut tablet, json!({"type":"undo","docId":id,"opId":"later-edit"})).await;
    event(&mut tablet, "applied").await;
    let retry: Value = complete().json(&json!({"revision":2})).send().await.unwrap().json().await.unwrap();
    assert_eq!(retry["revision"], 1);
    assert_eq!(
        owned(reqwest::Method::GET, format!("{base}/image.png")).send().await.unwrap().bytes().await.unwrap(),
        bytes
    );
    let pending: Value = owned(reqwest::Method::GET, base.clone()).send().await.unwrap().json().await.unwrap();
    assert_eq!(pending["status"], "pending", "reading is not delivery acknowledgement");
    let hash = pending["imageSha256"].as_str().unwrap();
    assert_eq!(hash, scribbleshot::config::sha256_hex(&bytes));
    for (thread, image_hash) in [("other-thread", hash), ("original-thread", "wrong-hash")] {
        assert_eq!(
            owned(reqwest::Method::POST, format!("{base}/ack"))
                .json(&json!({"host":"amp","conversationId":thread,"imageSha256":image_hash}))
                .send()
                .await
                .unwrap()
                .status(),
            StatusCode::CONFLICT
        );
    }
    drop(tablet);
    drop(server);
    let restarted = Server::start(home.path()).await;
    let (mut tablet, welcome) = restarted.connect("tablet").await;
    assert_eq!(welcome["documents"][0]["annotationReturn"]["status"], "pending");
    let route = format!("{}/v1/returns/{request_id}", restarted.base);
    let owned = |method, url: String| {
        http.request(method, url).bearer_auth(&restarted.token).header("X-ScribbleShot-Return-Token", &claim)
    };
    let restored: Value = owned(reqwest::Method::GET, route.clone()).send().await.unwrap().json().await.unwrap();
    assert_eq!(restored, pending);
    send(&mut tablet, json!({"type":"close_doc","docId":id,"opId":"close-pending"})).await;
    event(&mut tablet, "ack").await;
    event(&mut tablet, "doc_closed").await;
    for _ in 0..2 {
        let ack: Value = owned(reqwest::Method::POST, format!("{route}/ack"))
            .json(&json!({"host":"amp","conversationId":"original-thread","imageSha256":hash}))
            .send()
            .await
            .unwrap()
            .error_for_status()
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(ack["status"], "delivered");
    }
    assert!(timeout(Duration::from_millis(100), tablet.next()).await.is_err(), "ack must not reopen a deleted image");
    drop(tablet);
    drop(restarted);
    let restarted = Server::start(home.path()).await;
    let (_, welcome) = restarted.connect("tablet").await;
    assert!(welcome["documents"].as_array().unwrap().is_empty());
    let status: Value = http.get(format!("{}/v1/returns/{request_id}", restarted.base))
        .bearer_auth(&restarted.token).header("X-ScribbleShot-Return-Token", &claim)
        .send().await.unwrap().json().await.unwrap();
    assert_eq!(status["status"], "delivered");
}

#[tokio::test]
async fn mcp_arrival_origin_is_live_only_and_preserves_existing_edits() {
    let home = TempDir::new().unwrap();
    let server = Server::start(home.path()).await;
    let http = Client::new();
    // No desktop editor is connected or started; the daemon alone delivers to a tablet.
    let (mut tablet, _) = server.connect("tablet").await;
    let mut ids = Vec::new();
    let mut first_snapshot = Value::Null;
    for origin in [None, Some("mcp"), Some("mcp"), None] {
        let mut request = http.post(format!("{}/v1/docs", server.base)).bearer_auth(&server.token);
        if let Some(origin) = origin {
            request = request.query(&[("origin", origin)]);
        }
        let response = request.body(original_png()).send().await.unwrap();
        assert_eq!(response.status(), StatusCode::CREATED);
        let summary: Value = response.json().await.unwrap();
        assert!(summary.get("origin").is_none(), "arrival metadata is not a document property");
        let added = event(&mut tablet, "doc_added").await;
        assert_eq!(added.get("origin"), origin.map(|value| json!(value)).as_ref());
        assert_eq!(added["document"]["id"], summary["id"]);
        assert!(added["document"].get("origin").is_none());
        assert!(!ids.contains(&summary["id"]), "each arrival creates a distinct document");
        ids.push(summary["id"].clone());
        if ids.len() == 1 {
            send(&mut tablet, json!({"type":"add_stroke","docId":ids[0],"opId":"keep-edit",
                "stroke":{"id":"keep-stroke","tool":"pen","color":"#FF0000FF","width":6.0,"points":[[7.0,9.0,1.0]]}})).await;
            event(&mut tablet, "applied").await;
            send(&mut tablet, json!({"type":"sync","docId":ids[0]})).await;
            first_snapshot = event(&mut tablet, "doc_snapshot").await["document"].clone();
        }
    }
    send(&mut tablet, json!({"type":"sync","docId":ids[0]})).await;
    assert_eq!(event(&mut tablet, "doc_snapshot").await["document"], first_snapshot);
    drop(tablet);
    drop(server);

    let restarted = Server::start(home.path()).await;
    let (_, welcome) = restarted.connect("tablet").await;
    assert!(welcome.get("origin").is_none(), "reconnect must not replay arrival focus hints");
    let documents = welcome["documents"].as_array().unwrap();
    assert_eq!(documents.len(), 4);
    assert_eq!(documents.iter().find(|doc| doc["id"] == ids[0]).unwrap(), &first_snapshot);
    for document in documents {
        assert!(document.get("origin").is_none());
        let persisted = std::fs::read_to_string(home.path().join("data/docs").join(document["id"].as_str().unwrap()).join("doc.json")).unwrap();
        assert!(!persisted.contains("\"origin\""));
    }
}

#[tokio::test]
async fn two_editors_share_history_export_and_reconnect_after_restart() {
    let home = TempDir::new().unwrap();
    let server = Server::start(home.path()).await;
    let http = Client::new();
    let (mut desktop, welcome) = server.connect("desktop").await;
    assert_eq!(welcome["documents"], json!([]));
    let (mut tablet, _) = server.connect("tablet").await;
    let input = home.path().join("CAD & notes.png");
    std::fs::write(&input, original_png()).unwrap();
    server.cli(home.path(), &["open", input.to_str().unwrap()]).await;
    let opened = event(&mut desktop, "doc_added").await;
    assert_eq!(event(&mut tablet, "doc_added").await, opened);
    let id = opened["document"]["id"].as_str().unwrap();
    assert_eq!(opened["document"]["title"], "CAD & notes.png");
    assert_eq!(opened["document"]["width"], 64);
    assert_eq!(opened["document"]["height"], 32);

    // A second session must remain unchanged when editing the first one.
    server.cli(home.path(), &["open", input.to_str().unwrap()]).await;
    let second = event(&mut desktop, "doc_added").await;
    assert_eq!(event(&mut tablet, "doc_added").await, second);
    assert_ne!(opened["document"]["id"], second["document"]["id"]);

    let stroke = json!({"id":"red-line","tool":"marker","color":"#FF0000FF","width":6.0,"points":[[7.0,9.0,1.0],[42.0,9.0,1.0]]});
    send(&mut tablet, json!({"type":"stroke_preview","docId":id,"strokeId":"red-line","tool":"marker","color":"#FF0000FF","width":6.0,"points":[[7.0,9.0,1.0]]})).await;
    assert_eq!(event(&mut desktop, "stroke_preview").await["clientId"], "tablet");
    send(&mut tablet, json!({"type":"sync","docId":id})).await;
    let preview_snapshot = event(&mut tablet, "doc_snapshot").await;
    assert_eq!(preview_snapshot["document"]["strokes"], json!([]));
    assert_eq!(preview_snapshot["document"]["revision"], 0);

    let op = json!({"type":"add_stroke","docId":id,"opId":"draw-1","stroke":stroke});
    send(&mut tablet, op.clone()).await;
    let added = event(&mut desktop, "applied").await;
    assert_eq!(event(&mut tablet, "applied").await, added);
    assert_eq!(added["revision"], 1);
    assert_eq!(added["add"][0]["seq"], 1);
    assert_eq!(added["add"][0]["id"], "red-line");
    send(&mut tablet, op.clone()).await;
    assert_eq!(event(&mut tablet, "ack").await["revision"], 1);

    send(&mut desktop, json!({"type":"undo","docId":id,"opId":"undo-1"})).await;
    let undone = event(&mut desktop, "applied").await;
    assert_eq!(event(&mut tablet, "applied").await, undone);
    assert_eq!(undone["revision"], 2);
    assert_eq!(undone["remove"], json!(["red-line"]));
    assert_eq!(undone["canRedo"], true);
    send(&mut tablet, json!({"type":"redo","docId":id,"opId":"redo-1"})).await;
    let redone = event(&mut desktop, "applied").await;
    assert_eq!(event(&mut tablet, "applied").await, redone);
    assert_eq!(redone["revision"], 3);
    assert_eq!(redone["add"], added["add"]);

    let output = home.path().join("annotated.png");
    server.cli(home.path(), &["export", id, output.to_str().unwrap()]).await;
    let exported = image::open(&output).unwrap().into_rgba8();
    assert_eq!(exported.dimensions(), (64, 32));
    assert_eq!(exported.get_pixel(20, 9).0, [255, 0, 0, 255]);
    assert_eq!(exported.get_pixel(20, 15).0, [255, 255, 255, 255]);
    let original = http
        .get(format!("{}/v1/docs/{id}/image", server.base))
        .bearer_auth(&server.token)
        .send()
        .await
        .unwrap()
        .bytes()
        .await
        .unwrap();
    let original = image::load_from_memory(&original).unwrap().into_rgba8();
    assert_eq!(original.get_pixel(20, 9).0, [255, 255, 255, 255], "export must not modify the original");

    drop(desktop);
    drop(tablet);
    drop(server);
    let restarted = Server::start(home.path()).await;
    let (mut tablet, welcome) = restarted.connect("tablet").await;
    let docs = welcome["documents"].as_array().unwrap();
    assert_eq!(docs.len(), 2, "export must keep both sessions open");
    let restored = docs.iter().find(|d| d["id"] == id).unwrap();
    assert_eq!(restored["strokes"], added["add"]);
    assert_eq!(restored["revision"], 3);
    let unchanged = docs.iter().find(|d| d["id"] == second["document"]["id"]).unwrap();
    assert_eq!(unchanged["revision"], 0);
    assert_eq!(unchanged["strokes"], json!([]));
    send(&mut tablet, op).await;
    assert_eq!(event(&mut tablet, "ack").await["revision"], 1, "deduplication survives restart");
    send(&mut tablet, json!({"type":"undo","docId":id,"opId":"undo-after-restart"})).await;
    let undone = event(&mut tablet, "applied").await;
    assert_eq!(undone["revision"], 4);
    assert_eq!(undone["remove"], json!(["red-line"]));
}

#[tokio::test]
async fn pairing_is_single_use_limited_and_persists_authorization() {
    let home = TempDir::new().unwrap();
    let server = Server::start(home.path()).await;
    let http = Client::new();
    for path in ["/v1/docs", "/v1/status", "/v1/docs/unknown/image"] {
        assert_eq!(http.get(format!("{}{path}", server.base)).send().await.unwrap().status(), StatusCode::UNAUTHORIZED);
    }
    let mut request = format!("ws://127.0.0.1:{}/v1/ws", server.port).into_client_request().unwrap();
    request.headers_mut().insert("Authorization", "Bearer wrong".parse().unwrap());
    assert!(
        matches!(connect_async(request).await, Err(tokio_tungstenite::tungstenite::Error::Http(r)) if r.status() == 401)
    );

    let code: Value = serde_json::from_str(&server.cli(home.path(), &["pair"]).await).unwrap();
    let pair = json!({"code":code["code"],"deviceName":"Test tablet"});
    let response = http.post(format!("{}/v1/pair", server.base)).json(&pair).send().await.unwrap();
    assert_eq!(response.status(), StatusCode::OK);
    let paired: Value = response.json().await.unwrap();
    let token = paired["token"].as_str().unwrap();
    assert_eq!(
        http.post(format!("{}/v1/pair", server.base)).json(&pair).send().await.unwrap().status(),
        StatusCode::UNAUTHORIZED
    );
    for path in ["/v1/pairing-codes", "/v1/capture?mode=screen", "/v1/docs/from-clipboard"] {
        assert_eq!(
            http.post(format!("{}{path}", server.base)).bearer_auth(token).send().await.unwrap().status(),
            StatusCode::FORBIDDEN
        );
    }
    assert_eq!(
        http.get(format!("{}/v1/docs", server.base)).bearer_auth(token).send().await.unwrap().status(),
        StatusCode::OK
    );

    let code: Value = serde_json::from_str(&server.cli(home.path(), &["pair"]).await).unwrap();
    for _ in 0..5 {
        assert_eq!(
            http.post(format!("{}/v1/pair", server.base))
                .json(&json!({"code":"invalid","deviceName":"Test"}))
                .send()
                .await
                .unwrap()
                .status(),
            StatusCode::UNAUTHORIZED
        );
    }
    assert_eq!(
        http.post(format!("{}/v1/pair", server.base))
            .json(&json!({"code":code["code"],"deviceName":"Test"}))
            .send()
            .await
            .unwrap()
            .status(),
        StatusCode::UNAUTHORIZED,
        "five failures invalidate even the correct code"
    );
    drop(server);
    let restarted = Server::start(home.path()).await;
    assert_eq!(
        http.get(format!("{}/v1/docs", restarted.base)).bearer_auth(token).send().await.unwrap().status(),
        StatusCode::OK
    );
}

#[tokio::test]
async fn executable_serves_and_exits_on_interrupt() {
    let home = TempDir::new().unwrap();
    let reservation = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = reservation.local_addr().unwrap().port().to_string();
    drop(reservation);
    let mut daemon = Command::new(env!("CARGO_BIN_EXE_scribbleshot"))
        .env("SCRIBBLESHOT_HOME", home.path())
        .args(["--port", &port, "serve", "--listen", "127.0.0.1"])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .spawn()
        .unwrap();
    let http = Client::new();
    timeout(Duration::from_secs(5), async {
        loop {
            if let Ok(response) = http.get(format!("http://127.0.0.1:{port}/v1/health")).send().await {
                assert_eq!(response.json::<Value>().await.unwrap(), json!({"ok":true,"protocol":1}));
                break;
            }
            assert!(daemon.try_wait().unwrap().is_none(), "daemon exited before becoming ready");
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    let second = timeout(
        Duration::from_secs(5),
        Command::new(env!("CARGO_BIN_EXE_scribbleshot"))
            .env("SCRIBBLESHOT_HOME", home.path())
            .args(["--port", "0", "serve", "--listen", "127.0.0.1"])
            .kill_on_drop(true)
            .output(),
    )
    .await
    .unwrap()
    .unwrap();
    assert!(!second.status.success(), "another port must not permit a second authority for the same store");
    assert!(Command::new("kill").args(["-INT", &daemon.id().unwrap().to_string()]).status().await.unwrap().success());
    assert!(timeout(Duration::from_secs(5), daemon.wait()).await.unwrap().unwrap().success());
}
