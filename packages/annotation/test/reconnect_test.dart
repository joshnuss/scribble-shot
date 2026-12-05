import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:scribbleshot_annotation/annotation.dart';
import 'package:test/test.dart';

final _fixtures = jsonDecode(
  File('../protocol/fixtures/messages.json').readAsStringSync(),
) as Map<String, dynamic>;
final _document = <String, dynamic>{
  ...(_fixtures['serverToClient'] as List)[1]['document']
      as Map<String, dynamic>,
  'id': 'doc',
};

/// Real HTTP/WebSocket peer; faults are injected at the public wire boundary.
class Peer {
  late HttpServer server;
  final sockets = <WebSocket>[];
  final messages = StreamController<Map<String, dynamic>>.broadcast();
  Future<void> Function(HttpRequest)? handle;
  int attempts = 0;

  Uri get endpoint => Uri.parse('http://127.0.0.1:${server.port}');

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      attempts++;
      await (handle ?? accept)(request);
    });
  }

  Future<void> accept(HttpRequest request, {bool welcome = true}) async {
    final socket = await WebSocketTransformer.upgrade(request);
    sockets.add(socket);
    socket.listen((raw) {
      final message = jsonDecode(raw as String) as Map<String, dynamic>;
      if (welcome && message['type'] == 'hello') {
        socket.add(
          jsonEncode({
            'type': 'welcome',
            'protocol': 1,
            'serverId': 'server',
            'clientId': message['clientId'],
            'documents': [_document],
          }),
        );
      }
      messages.add(message);
    });
  }

  Future<Map<String, dynamic>> next(String type) => messages.stream
      .firstWhere((message) => message['type'] == type)
      .timeout(const Duration(seconds: 5));

  Future<void> close() async {
    for (final socket in sockets) {
      await socket.close();
    }
    await server.close(force: true);
    await messages.close();
  }
}

Future<void> waitFor(SyncClient client, bool Function() condition) async {
  if (condition()) return;
  await client.changes
      .firstWhere((_) => condition())
      .timeout(const Duration(seconds: 5));
}

void main() {
  late Directory data;
  late Peer peer;
  late SyncClient client;
  late List<Map<String, dynamic>> errors;
  late StreamSubscription<Map<String, dynamic>> events;

  Future<void> open(Uri endpoint, Directory directory) async {
    client = await SyncClient.open(
      endpoint: endpoint,
      token: 'test-token',
      directory: directory,
      deviceName: 'Reconnect test',
    );
    events = client.events
        .where((e) => e['type'] == 'client_error')
        .listen(errors.add);
  }

  setUp(() async {
    data = await Directory.systemTemp.createTemp('scribbleshot-reconnect-');
    peer = Peer();
    await peer.start();
    errors = [];
    await open(peer.endpoint, data);
    await client.connect();
  });

  tearDown(() async {
    await events.cancel();
    await client.dispose();
    await peer.close();
    await data.delete(recursive: true);
  });

  for (final closeCode in [null, 1002]) {
    test(
      'socket loss ($closeCode) retries automatically and replays the same pending edit',
      () async {
        final sent = peer.next('add_stroke');
        await client.addStroke(
          'doc',
          Stroke(
            id: 'pending',
            tool: Brush.pen,
            color: '#2266BBFF',
            width: 8,
            points: [Sample(15, 21, 1)],
          ),
        );
        final original = await sent;
        final replay = peer.next('add_stroke');
        await peer.sockets.last.close(closeCode);
        await waitFor(client, () => !client.connected);
        expect(client.pendingCount, 1);
        expect(client.visibleStrokes('doc').single.id, 'pending');
        expect(await replay, original);
        await waitFor(client, () => client.connected);
        expect(
          client.pendingCount,
          1,
          reason: 'Only an ack may discard the edit',
        );
        expect(client.lastError, isNull);
        expect(errors, isEmpty);
      },
    );
  }

  test('resume replaces a stale socket immediately and coalesces concurrent connects', () async {
    final first = peer.sockets.single;
    final states = <ConnectionState>[];
    final changes = client.changes.listen((_) => states.add(client.state));
    addTearDown(changes.cancel);
    final reconnected = client.changes.firstWhere((_) => client.connected);
    final hello = peer.next('hello');
    final resumed = client.resume();
    expect(client.state, ConnectionState.offline);
    await hello;
    await Future.wait([resumed, client.connect(), client.connect()]);
    await reconnected.timeout(const Duration(seconds: 2));
    expect(client.connected, isTrue);
    expect(peer.attempts, 2);
    expect(peer.sockets.last, isNot(same(first)));
    expect(
      states,
      containsAllInOrder([
        ConnectionState.offline,
        ConnectionState.connecting,
        ConnectionState.connected,
      ]),
    );
    expect(errors, isEmpty);
  });

  for (final stage in ['upgrade', 'welcome']) {
    test(
      'resume cancels a stalled $stage without waiting ten seconds',
      () async {
        await client.disconnect();
        final entered = Completer<HttpRequest>();
        peer.handle = (request) async {
          if (stage == 'welcome') await peer.accept(request, welcome: false);
          entered.complete(request);
        };
        final attempt = client.connect();
        final cancelled = expectLater(attempt, throwsA(isA<SocketException>()));
        final request = await entered.future;
        peer.handle = null;
        await client.resume().timeout(const Duration(seconds: 2));
        await cancelled;
        expect(client.connected, isTrue);
        if (stage == 'upgrade') {
          // A late upgrade from the invalidated epoch must not replace the new
          // socket, emit an error, or leak a live connection.
          final late = await WebSocketTransformer.upgrade(request);
          final closed = Completer<void>();
          late.listen((_) {}, onDone: closed.complete);
          await closed.future.timeout(const Duration(seconds: 2));
        }
        expect(client.connected, isTrue);
        expect(errors, isEmpty);
      },
    );

    test('$stage timeout is quiet and the next attempt recovers', () async {
      await client.disconnect();
      HttpRequest? stalled;
      peer.handle = (request) async {
        stalled = request;
        if (stage == 'welcome') await peer.accept(request, welcome: false);
      };
      await expectLater(client.connect(), throwsA(isA<TimeoutException>()));
      expect(client.state, ConnectionState.offline);
      expect(client.lastError, 'Disconnected. Reconnecting automatically.');
      expect(errors, isEmpty);
      peer.handle = null;
      if (stage == 'upgrade') {
        stalled!.response.statusCode = HttpStatus.serviceUnavailable;
        await stalled!.response.close();
      }
      await waitFor(client, () => client.connected);
      expect(client.lastError, isNull);
      expect(errors, isEmpty);
    });
  }

  test(
    'repeated temporary upgrade failures do not emit client_error',
    () async {
      await client.disconnect();
      peer.handle = (request) async {
        request.response.statusCode = HttpStatus.serviceUnavailable;
        await request.response.close();
      };
      await expectLater(client.connect(), throwsA(isA<WebSocketException>()));
      await waitFor(
        client,
        () => peer.attempts >= 3 && client.state == ConnectionState.offline,
      );
      expect(errors, isEmpty);
      peer.handle = null;
      await client.resume().timeout(const Duration(seconds: 2));
      expect(client.connected, isTrue);
    },
  );

  for (final code in [401, 403]) {
    test(
      'HTTP $code reports one actionable pairing error and stops retrying',
      () async {
        await client.disconnect();
        peer.handle = (request) async {
          request.response.statusCode = code;
          await request.response.close();
        };
        await expectLater(client.connect(), throwsA(isA<WebSocketException>()));
        await Future<void>.delayed(const Duration(milliseconds: 1200));
        await client.resume();
        expect(peer.attempts, 2);
        expect(errors, hasLength(1));
        expect(errors.single['message'], contains('Pair this device again'));
        expect(client.state, ConnectionState.offline);
        peer.handle = null;
        await client.connect();
        expect(
          client.connected,
          isTrue,
          reason: 'Explicit retry is still allowed',
        );
      },
    );
  }

  for (final malformed in [false, true]) {
    test(
      'HTTP ${malformed ? 'protocol errors remain actionable' : 'connection loss is retried quietly'}',
      () async {
        await client.disconnect();
        peer.handle = (request) async {
          final socket = await request.response.detachSocket(
            writeHeaders: false,
          );
          if (malformed) {
            socket.write('not an HTTP response\r\n\r\n');
            await socket.flush();
          }
          socket.destroy();
        };
        await expectLater(client.connect(), throwsA(isA<HttpException>()));
        if (malformed) {
          await Future<void>.delayed(const Duration(milliseconds: 1200));
          expect(errors, hasLength(1));
          expect(peer.attempts, 2);
        } else {
          expect(errors, isEmpty);
          peer.handle = null;
          await waitFor(client, () => client.connected);
        }
      },
    );
  }

  test(
    'server policy close reports its reason once instead of reconnecting',
    () async {
      await peer.sockets.last.close(1008, 'Pair this device again');
      await waitFor(client, () => !client.connected);
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      expect(errors, hasLength(1));
      expect(errors.single['message'], contains('Pair this device again'));
      expect(peer.attempts, 1);
    },
  );

  for (final malformed in [false, true]) {
    test(
      '${malformed ? 'malformed protocol' : 'handshake rejection'} is reported once, not retried',
      () async {
        await client.disconnect();
        peer.handle = (request) async {
          await peer.accept(request, welcome: false);
          peer.sockets.last.add(
            malformed
                ? 'not JSON'
                : jsonEncode({
                    'type': 'error',
                    'message': 'Unsupported protocol; update the app',
                  }),
          );
        };
        await expectLater(client.connect(), throwsFormatException);
        await Future<void>.delayed(const Duration(milliseconds: 1200));
        expect(peer.attempts, 2);
        expect(errors, hasLength(1));
        if (!malformed)
          expect(errors.single['message'], contains('update the app'));
        expect(client.state, ConnectionState.offline);
      },
    );
  }

  test('explicit disconnect cancels a pending upgrade promptly and resume stays stopped', () async {
    await client.disconnect();
    final entered = Completer<HttpRequest>();
    peer.handle = (request) async => entered.complete(request);
    final cancelled = expectLater(
      client.connect(),
      throwsA(isA<SocketException>()),
    );
    final request = await entered.future;
    await client.disconnect().timeout(const Duration(seconds: 2));
    await cancelled;
    await client.resume();
    request.response.statusCode = 503;
    await request.response.close();
    await Future<void>.delayed(const Duration(milliseconds: 1200));
    expect(client.state, ConnectionState.offline);
    expect(peer.attempts, 2);
    expect(errors, isEmpty);
  });

  test(
    'heartbeat detects a blackholed TCP connection and reconnects',
    () async {
      await events.cancel();
      await client.dispose();
      final proxy = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final sockets = <Socket>[];
      var connections = 0;
      var blackhole = false;
      proxy.listen((downstream) async {
        final first = ++connections == 1;
        final upstream = await Socket.connect(
          InternetAddress.loopbackIPv4,
          peer.server.port,
        );
        sockets.addAll([downstream, upstream]);
        downstream.listen((bytes) {
          if (!(first && blackhole)) upstream.add(bytes);
        }, onDone: upstream.destroy);
        upstream.listen((bytes) {
          if (!(first && blackhole)) downstream.add(bytes);
        }, onDone: downstream.destroy);
      });
      addTearDown(() async {
        for (final socket in sockets) {
          socket.destroy();
        }
        await proxy.close();
      });
      await open(
        Uri.parse('http://127.0.0.1:${proxy.port}'),
        Directory('${data.path}/proxied'),
      );
      await client.connect();
      blackhole = true;
      final disconnected = client.changes.firstWhere((_) => !client.connected);
      await disconnected.timeout(const Duration(seconds: 35));
      await waitFor(client, () => client.connected);
      expect(connections, 2);
      expect(errors, isEmpty);
    },
    timeout: const Timeout(Duration(seconds: 40)),
  );
}
