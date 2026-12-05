import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'model.dart';

enum ConnectionState { offline, connecting, connected }

/// One instance per editor process, with its own private application-data directory.
/// Credentials are supplied by the host app and are never written to the cache.
final class SyncClient {
  final Uri endpoint;
  final String _token, deviceName;
  final Directory directory;
  final HttpClient _http = HttpClient()
    ..connectionTimeout = const Duration(seconds: 10);
  final _changes = StreamController<void>.broadcast();
  final _events = StreamController<Map<String, dynamic>>.broadcast();
  final _documents = <String, Document>{};
  final _pending = <Map<String, dynamic>>[];
  final _syncing = <String>{};
  final _previews = <(String, String, String), Stroke>{};
  final _cursors = <String, Map<String, dynamic>>{};
  final _expiry = <Object, Timer>{};
  Future<void> _tail = Future.value();
  Future<void>? _connecting;
  Completer<void>? _ready;
  WebSocket? _socket;
  Timer? _retry;
  int _epoch = 0, _retrySeconds = 1;
  bool _wanted = false, _disposed = false;
  late final String clientId;
  String? _serverId;
  ConnectionState _state = ConnectionState.offline;
  String? lastError;

  SyncClient._(this.endpoint, this._token, this.directory, this.deviceName) {
    if (!['http', 'https'].contains(endpoint.scheme) ||
        endpoint.host.isEmpty ||
        endpoint.userInfo.isNotEmpty ||
        !['', '/'].contains(endpoint.path) ||
        endpoint.hasQuery ||
        endpoint.hasFragment) {
      throw ArgumentError(
        'Expected an HTTP(S) server origin without credentials, path, or query',
      );
    }
    _http.findProxy = (_) => 'DIRECT';
  }

  static Future<SyncClient> open({
    required Uri endpoint,
    required String token,
    required Directory directory,
    required String deviceName,
  }) async {
    final client = SyncClient._(endpoint, token, directory, deviceName);
    try {
      await directory.create(recursive: true);
      if (Platform.isLinux) {
        final result = await Process.run('chmod', ['700', directory.path]);
        if (result.exitCode != 0)
          throw FileSystemException(
            'Cannot protect client data directory',
            directory.path,
          );
      }
      if (await client._cache.exists()) {
        final data = jsonDecode(
          await client._cache.readAsString(),
        ) as Map<String, dynamic>;
        if (data['version'] != 1 || data['endpoint'] != endpoint.toString()) {
          throw const FormatException(
            'Client cache belongs to another endpoint or version',
          );
        }
        client.clientId = data['clientId'] as String;
        if (!validId(client.clientId))
          throw const FormatException('Invalid cached client ID');
        client._serverId = data['serverId'] as String?;
        for (final json in data['documents'] as List) {
          final doc = Document.fromJson(json as Map<String, dynamic>);
          client._documents[doc.id] = doc;
        }
        for (final json in data['pending'] as List) {
          final op = json as Map<String, dynamic>;
          if (!['add_stroke', 'erase'].contains(op['type']) ||
              !validId(op['docId'] as String) ||
              !validId(op['opId'] as String))
            throw const FormatException('Invalid cached operation');
          if (op['type'] == 'add_stroke')
            Stroke.fromJson(op['stroke'] as Map<String, dynamic>);
          if (op['type'] == 'erase') (op['strokeIds'] as List).cast<String>();
          client._pending.add(op);
        }
      } else {
        client.clientId = newId();
        await client._save();
      }
      return client;
    } catch (_) {
      await client.dispose();
      rethrow;
    }
  }

  File get _cache => File('${directory.path}/state.json');
  ConnectionState get state => _state;
  bool get connected => state == ConnectionState.connected;
  int get pendingCount => _pending.length;
  Map<String, Document> get documents => Map.unmodifiable(_documents);
  Stream<void> get changes => _changes.stream;

  /// Server events plus client_error notices, for notifications and user-visible failures.
  Stream<Map<String, dynamic>> get events => _events.stream;
  Map<(String, String, String), Stroke> get previews =>
      Map.unmodifiable(_previews);
  Map<String, Map<String, dynamic>> get cursors => Map.unmodifiable(_cursors);

  List<Stroke> visibleStrokes(String docId) {
    final strokes = {
      for (final stroke in _documents[docId]?.strokes ?? <Stroke>[])
        stroke.id: stroke,
    };
    for (final op in _pending.where((op) => op['docId'] == docId)) {
      if (op['type'] == 'add_stroke') {
        final stroke = Stroke.fromJson(op['stroke'] as Map<String, dynamic>);
        strokes.putIfAbsent(stroke.id, () => stroke);
      } else {
        for (final id in op['strokeIds'] as List) {
          strokes.remove(id);
        }
      }
    }
    return List.unmodifiable(strokes.values);
  }

  Future<T> _serial<T>(FutureOr<T> Function() action) {
    final next = _tail.then((_) {
      if (_disposed) throw StateError('Client disposed');
      return action();
    });
    _tail = next.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return next;
  }

  Future<void> _save() async {
    final temporary = File('${_cache.path}.tmp');
    await temporary.writeAsString(
      jsonEncode({
        'version': 1,
        'endpoint': endpoint.toString(),
        'clientId': clientId,
        'serverId': _serverId,
        'documents': _documents.values.map((d) => d.toJson()).toList(),
        'pending': _pending,
      }),
      flush: true,
    );
    await temporary.rename(_cache.path);
  }

  void _notify() {
    if (!_disposed) _changes.add(null);
  }

  void _report(Object error) {
    lastError = error.toString();
    if (!_disposed) _events.add({'type': 'client_error', 'message': lastError});
    _notify();
  }

  // Transport interruptions are represented by connection state, not a snackbar
  // for every retry. Upgrade/authentication and protocol failures remain visible.
  bool _transient(Object error) =>
      error is TimeoutException ||
      error is SocketException ||
      // dart:io also wraps connection loss during the upgrade in HttpException.
      // Do not hide malformed HTTP responses or other protocol failures.
      (error is HttpException &&
          [
            'Connection closed',
            'Connection reset',
            'Connection timed out',
            'Socket closed',
            'Broken pipe',
          ].any(error.message.startsWith)) ||
      (error is WebSocketException &&
          (error.httpStatusCode == 408 ||
              error.httpStatusCode == 429 ||
              (error.httpStatusCode != null &&
                  error.httpStatusCode! >= 500 &&
                  error.httpStatusCode! <= 599)));

  Future<void> connect() {
    if (_disposed) return Future.error(StateError('Client disposed'));
    _wanted = true;
    if (connected) return Future.value();
    return _connecting ??= _connect().whenComplete(() {
      _connecting = null;
    });
  }

  /// Replace a possibly stale socket immediately after returning from sleep.
  /// Explicit disconnects and actionable failures stay stopped until connect().
  /// Documents and durable pending operations are retained and replayed normally.
  Future<void> resume() async {
    if (!_wanted || _disposed) return;
    _retrySeconds = 1;
    _lost(_epoch);
    await _connecting?.catchError((Object _) {});
    if (_wanted && !_disposed) await connect();
  }

  Future<void> _connect() async {
    _retry?.cancel();
    final epoch = ++_epoch;
    final ready = _ready = Completer<void>();
    _state = ConnectionState.connecting;
    _notify();
    try {
      final uri = endpoint.replace(
        scheme: endpoint.scheme == 'https' ? 'wss' : 'ws',
        path: '/v1/ws',
      );
      final opening = WebSocket.connect(
        uri.toString(),
        headers: {'Authorization': 'Bearer $_token'},
        customClient: _http,
      );
      // A TCP/upgrade attempt may finish after timeout or disposal; do not leak that late socket.
      unawaited(
        opening.then<void>((socket) {
          if (epoch != _epoch || _disposed) unawaited(socket.close());
        }, onError: (Object _, StackTrace __) {}),
      );
      // Listen for cancellation even during the HTTP upgrade, so resume and
      // disconnect do not have to wait for an old attempt's timeout.
      final socket = await Future.any<WebSocket>([
        opening.timeout(const Duration(seconds: 10)),
        ready.future.then<WebSocket>(
          (_) => throw StateError('Connection cancelled'),
        ),
      ]);
      if (epoch != _epoch || _disposed)
        throw StateError('Connection cancelled');
      _socket = socket;
      // A half-open connection otherwise looks connected indefinitely after
      // sleep or a network change. Dart closes it if a pong is not received.
      socket.pingInterval = const Duration(seconds: 15);
      socket.listen(
        (frame) {
          unawaited(
            _serial(() async {
              if (epoch == _epoch)
                await _receive(
                  jsonDecode(frame as String) as Map<String, dynamic>,
                  epoch,
                );
            }).catchError((Object error) {
              _lost(epoch, error: error);
            }),
          );
        },
        onError: (Object error) {
          _lost(epoch, error: error);
        },
        onDone: () {
          unawaited(
            _serial(() {
              final code = socket.closeCode;
              _lost(
                epoch,
                // dart:io also synthesizes 1002 for underlying socket errors,
                // including a connection lost across Android sleep. It is not
                // evidence that pairing or our JSON protocol is invalid.
                error: [1003, 1007, 1008, 1010].contains(code)
                    ? FormatException(
                        'Server closed connection ($code): ${socket.closeReason ?? 'protocol or pairing error'}',
                      )
                    : null,
              );
            }).catchError((Object _) {}),
          );
        },
      );
      socket.add(
        jsonEncode({
          'type': 'hello',
          'protocol': 1,
          'clientId': clientId,
          'deviceName': deviceName,
        }),
      );
      await ready.future.timeout(const Duration(seconds: 10));
    } catch (error) {
      _lost(epoch, error: error);
      rethrow;
    }
  }

  void _lost(int epoch, {Object? error}) {
    if (epoch != _epoch) return;
    _epoch++;
    _retry?.cancel();
    if (error != null) {
      if (_transient(error)) {
        lastError = 'Disconnected. Reconnecting automatically.';
      } else {
        _wanted = false;
        _report(
          error is WebSocketException &&
                  [401, 403].contains(error.httpStatusCode)
              ? 'Pairing is no longer authorized (HTTP ${error.httpStatusCode}). Pair this device again.'
              : error,
        );
      }
    } else if (_wanted) {
      lastError = 'Disconnected. Reconnecting automatically.';
    }
    final socket = _socket;
    _socket = null;
    if (socket != null) unawaited(socket.close());
    if (_ready != null && !_ready!.isCompleted)
      _ready!.completeError(
        error ?? const SocketException('Connection closed before welcome'),
      );
    _state = ConnectionState.offline;
    _syncing.clear();
    _clearPresence();
    _notify();
    if (_wanted && !_disposed) {
      _retry = Timer(Duration(seconds: _retrySeconds), () {
        unawaited(connect().catchError((Object _) {}));
      });
      _retrySeconds = (_retrySeconds * 2).clamp(1, 30);
    }
  }

  Future<void> disconnect() async {
    _wanted = false;
    _retry?.cancel();
    _lost(_epoch);
    await _tail;
    await _connecting?.catchError((Object _) {});
  }

  Future<void> dispose() async {
    if (_disposed) return;
    await disconnect();
    _disposed = true;
    _http.close(force: true);
    await _changes.close();
    await _events.close();
  }

  Future<String> addStroke(String docId, Stroke stroke) => _enqueue(docId, {
    'type': 'add_stroke',
    'stroke': stroke.toJson()..remove('seq'),
  });
  Future<String> erase(String docId, Iterable<String> ids) =>
      _enqueue(docId, {'type': 'erase', 'strokeIds': ids.toSet().toList()});

  Future<String> _enqueue(String docId, Map<String, dynamic> op) => _serial(
    () async {
      if (!_documents.containsKey(docId)) throw StateError('Unknown document');
      op.addAll({'docId': docId, 'opId': newId()});
      _pending.add(op);
      try {
        await _save();
      } catch (_) {
        _pending.remove(op);
        rethrow;
      }
      _notify();
      if (connected) _socket!.add(jsonEncode(op));
      return op['opId'] as String;
    },
  );

  void _send(Map<String, dynamic> message) {
    if (!connected) throw StateError('This action requires a connection');
    _socket!.add(jsonEncode(message));
  }

  void undo(String docId) =>
      _send({'type': 'undo', 'docId': docId, 'opId': newId()});
  void redo(String docId) =>
      _send({'type': 'redo', 'docId': docId, 'opId': newId()});
  void closeDocument(String docId) =>
      _send({'type': 'close_doc', 'docId': docId, 'opId': newId()});

  /// Sent by the tablet UI only after the selected image has rendered.
  void documentOpened(String docId) =>
      _send({'type': 'doc_opened', 'docId': docId});
  String copyToDesktop(String docId) {
    final id = newId();
    _send({'type': 'copy_to_clipboard', 'docId': docId, 'requestId': id});
    return id;
  }

  Future<Map<String, dynamic>> returnToAssistant(String docId) async {
    if (!connected || pendingCount != 0) {
      throw StateError('Sync edits before returning the image');
    }
    final doc = _documents[docId]!;
    final bytes = await request(
      'POST',
      '/v1/docs/$docId/return',
      body: utf8.encode(jsonEncode({'revision': doc.revision})),
      contentType: ContentType.json,
    );
    return jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
  }

  void preview(String docId, Stroke batch) {
    if (connected)
      _send({
        'type': 'stroke_preview',
        'docId': docId,
        'strokeId': batch.id,
        'tool': batch.tool.name,
        'color': batch.color,
        'width': batch.width,
        'points': batch.points.map((p) => p.toJson()).toList(),
      });
  }

  void cancelPreview(String docId, String strokeId) {
    if (connected)
      _send({
        'type': 'stroke_preview_cancel',
        'docId': docId,
        'strokeId': strokeId,
      });
  }

  void cursor(String? docId, {double x = 0, double y = 0, bool hover = false}) {
    if (connected)
      _send({'type': 'cursor', 'docId': docId, 'x': x, 'y': y, 'hover': hover});
  }

  void _sync(String id) {
    if (_syncing.add(id)) _send({'type': 'sync', 'docId': id});
  }

  Future<void> _receive(Map<String, dynamic> message, int epoch) async {
    final type = message['type'] as String;
    if (type == 'error' && !connected) {
      throw FormatException(
        'Server rejected connection: ${message['message'] ?? message['error'] ?? 'invalid handshake'}',
      );
    }
    if (type != 'welcome' && !connected)
      throw const FormatException('Expected welcome before document events');
    var durable = true;
    switch (type) {
      case 'welcome':
        if (_state != ConnectionState.connecting ||
            message['protocol'] != 1 ||
            message['clientId'] != clientId ||
            (_serverId != null && _serverId != message['serverId'])) {
          _wanted = false;
          throw const FormatException(
            'Server identity or protocol changed; pending work was not sent',
          );
        }
        final docs = (message['documents'] as List)
            .map((d) => Document.fromJson(d as Map<String, dynamic>))
            .toList();
        _serverId = message['serverId'] as String;
        _documents
          ..clear()
          ..addAll({for (final d in docs) d.id: d});
        await _save();
        if (epoch != _epoch || _disposed) return;
        _state = ConnectionState.connected;
        _retrySeconds = 1;
        lastError = null;
        for (final op in _pending) {
          _send(op);
        }
        _ready!.complete();
        durable = false;
      case 'doc_added' || 'doc_snapshot':
        final doc = Document.fromJson(
          message['document'] as Map<String, dynamic>,
        );
        _documents[doc.id] = doc;
        _syncing.remove(doc.id);
        // Replaying after reconciliation obtains duplicate acks for edits present in the snapshot.
        if (type == 'doc_snapshot') {
          for (final op in _pending.where((p) => p['docId'] == doc.id)) {
            _send(op);
          }
        }
      case 'doc_closed':
        final id = message['docId'] as String;
        _documents.remove(id);
        _syncing.remove(id);
        if (_pending.any((p) => p['docId'] == id))
          _report(
            StateError('Document closed; pending edits could not be applied'),
          );
        _pending.removeWhere((p) => p['docId'] == id);
        for (final key in _previews.keys.where((k) => k.$1 == id).toList()) {
          _removePreview(key);
        }
      case 'applied':
        final id = message['docId'] as String,
            doc = _documents[message['docId']];
        if (doc == null ||
            _syncing.contains(id) ||
            message['revision'] != doc.revision + 1) {
          _sync(id);
          durable = false;
        } else {
          _documents[id] = doc.apply(message);
          _pending.removeWhere(
            (p) => p['opId'] == message['opId'] && p['docId'] == id,
          );
          for (final stroke in message['add'] as List) {
            _removePreview((
              id,
              message['clientId'] as String,
              stroke['id'] as String,
            ));
          }
        }
      case 'ack':
        final id = message['docId'] as String;
        if ((message['revision'] as int) > (_documents[id]?.revision ?? -1)) {
          _sync(id);
          durable = false;
        } else {
          _pending.removeWhere(
            (p) => p['docId'] == id && p['opId'] == message['opId'],
          );
        }
      case 'rejected':
        _pending.removeWhere(
          (p) => p['docId'] == message['docId'] && p['opId'] == message['opId'],
        );
      case 'stroke_preview':
        final key = (
          message['docId'] as String,
          message['clientId'] as String,
          message['strokeId'] as String,
        );
        final batch = Stroke.fromJson({...message, 'id': key.$3});
        _previews[key] = Stroke(
          id: batch.id,
          tool: batch.tool,
          color: batch.color,
          width: batch.width,
          points: [...?_previews[key]?.points, ...batch.points],
        );
        _expiry.remove(key)?.cancel();
        _expiry[key] = Timer(const Duration(seconds: 5), () {
          _removePreview(key);
          _notify();
        });
        durable = false;
      case 'stroke_preview_cancel':
        _removePreview((
          message['docId'] as String,
          message['clientId'] as String,
          message['strokeId'] as String,
        ));
        durable = false;
      case 'cursor':
        final id = message['clientId'] as String;
        _expiry.remove(id)?.cancel();
        if (message['docId'] == null) {
          _cursors.remove(id);
        } else {
          _cursors[id] = Map.unmodifiable(message);
          _expiry[id] = Timer(const Duration(seconds: 2), () {
            _cursors.remove(id);
            _expiry.remove(id);
            _notify();
          });
        }
        durable = false;
      case 'peer_left':
        final id = message['clientId'] as String;
        _cursors.remove(id);
        _expiry.remove(id)?.cancel();
        for (final key in _previews.keys.where((k) => k.$2 == id).toList()) {
          _removePreview(key);
        }
        durable = false;
      default:
        durable = false;
    }
    if (durable) await _save();
    if (!_disposed) _events.add(Map.unmodifiable(message));
    _notify();
  }

  void _removePreview((String, String, String) key) {
    _previews.remove(key);
    _expiry.remove(key)?.cancel();
  }

  void _clearPresence() {
    for (final timer in _expiry.values) {
      timer.cancel();
    }
    _expiry.clear();
    _previews.clear();
    _cursors.clear();
  }

  /// Fetch once per content hash. Previously fetched originals remain available offline.
  Future<Uint8List> image(String docId) async {
    final doc = _documents[docId];
    if (doc == null) throw StateError('Unknown document');
    final cache = File('${directory.path}/${doc.imageSha256}.png');
    if (await cache.exists()) {
      final bytes = await cache.readAsBytes();
      if (sha256.convert(bytes).toString() == doc.imageSha256) return bytes;
    }
    final bytes = await request('GET', '/v1/docs/$docId/image');
    if (sha256.convert(bytes).toString() != doc.imageSha256)
      throw const FormatException('Image hash mismatch');
    await cache.writeAsBytes(bytes, flush: true);
    return bytes;
  }

  /// Authenticated daemon HTTP operations for the native host UI.
  Future<Uint8List> request(
    String method,
    String path, {
    Map<String, String>? query,
    List<int>? body,
    ContentType? contentType,
  }) async {
    if (_disposed) throw StateError('Client disposed');
    final request = await _http.openUrl(
      method,
      endpoint.replace(path: path, queryParameters: query),
    );
    request.followRedirects = false;
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
    if (body != null) {
      request.headers.contentType = contentType ?? ContentType.binary;
      request.add(body);
    }
    final response = await request.close().timeout(
      const Duration(seconds: 120),
    );
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response.timeout(const Duration(seconds: 30))) {
      bytes.add(chunk);
    }
    final data = bytes.takeBytes();
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw HttpException(
        '${response.statusCode}: ${utf8.decode(data, allowMalformed: true)}',
      );
    }
    return data;
  }
}
