import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:scribbleshot_annotation/annotation.dart';
import 'package:test/test.dart';

final _fixtures = jsonDecode(
  File('../protocol/fixtures/messages.json').readAsStringSync(),
) as Map<String, dynamic>;
final _empty = <String, dynamic>{
  ...(_fixtures['serverToClient'] as List)[1]['document']
      as Map<String, dynamic>,
  'id': 'doc',
};
Stroke stroke(String id) => Stroke(
  id: id,
  tool: Brush.pen,
  color: '#2266BBFF',
  width: 8,
  points: [Sample(15, 21, 0.5), Sample(70, 38, 1)],
);

Future<void> waitFor(SyncClient client, bool Function() condition) async {
  if (condition()) return;
  await client.changes
      .firstWhere((_) => condition())
      .timeout(const Duration(seconds: 8));
}

class Peer {
  late HttpServer server;
  WebSocket? socket;
  final requests = StreamController<Map<String, dynamic>>.broadcast();
  String serverId = 'test-server';
  List<Map<String, dynamic>> documents = [_empty];
  final sockets = <WebSocket>[];

  Uri get endpoint => Uri.parse('http://127.0.0.1:${server.port}');
  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      expect(
        request.headers.value(HttpHeaders.authorizationHeader),
        'Bearer test-token',
      );
      final ws = await WebSocketTransformer.upgrade(request);
      socket = ws;
      sockets.add(ws);
      ws.listen((raw) {
        final message = jsonDecode(raw as String) as Map<String, dynamic>;
        if (message['type'] == 'hello') {
          ws.add(
            jsonEncode({
              'type': 'welcome',
              'protocol': 1,
              'serverId': serverId,
              'clientId': message['clientId'],
              'documents': documents,
            }),
          );
        }
        requests.add(message);
      });
    });
  }

  Future<Map<String, dynamic>> next(String type) => requests.stream
      .firstWhere((m) => m['type'] == type)
      .timeout(const Duration(seconds: 8));
  void send(Map<String, dynamic> message) => socket!.add(jsonEncode(message));
  Future<void> close() async {
    for (final socket in sockets) {
      await socket.close();
    }
    await server.close(force: true);
    await requests.close();
  }
}

void main() {
  late Directory data;
  late Peer peer;
  late SyncClient client;

  setUp(() async {
    data = await Directory.systemTemp.createTemp('scribbleshot-client-test-');
    peer = Peer();
    await peer.start();
    client = await SyncClient.open(
      endpoint: peer.endpoint,
      token: 'test-token',
      directory: data,
      deviceName: 'Test',
    );
    await client.connect();
  });
  tearDown(() async {
    await client.dispose();
    await peer.close();
    await data.delete(recursive: true);
  });

  test(
    'unacknowledged work survives restart and a welcome does not draw it twice',
    () async {
      final request = peer.next('add_stroke');
      final opId = await client.addStroke('doc', stroke('one'));
      final original = await request;
      expect(client.pendingCount, 1);
      await client.dispose();
      peer.documents = [
        {
          ..._empty,
          'revision': 1,
          'canUndo': true,
          'strokes': [
            {...stroke('one').toJson(), 'seq': 1},
          ],
        },
      ];
      client = await SyncClient.open(
        endpoint: peer.endpoint,
        token: 'test-token',
        directory: data,
        deviceName: 'Test',
      );
      expect(client.pendingCount, 1);
      final resend = peer.next('add_stroke');
      await client.connect();
      expect(
        await resend,
        original,
        reason: 'replay must retain the operation ID',
      );
      expect(client.visibleStrokes('doc').map((s) => s.id), ['one']);
      expect(client.visibleStrokes('doc').single.seq, 1);
      peer.send({'type': 'ack', 'docId': 'doc', 'opId': opId, 'revision': 1});
      await waitFor(client, () => client.pendingCount == 0);
    },
  );

  test('revision gaps keep pending edits until a snapshot and duplicate ack reconcile them', () async {
    final request = peer.next('add_stroke');
    final opId = await client.addStroke('doc', stroke('one'));
    await request;
    final sync = peer.next('sync');
    peer.send({
      'type': 'applied',
      'docId': 'doc',
      'revision': 2,
      'opId': opId,
      'clientId': client.clientId,
      'add': [
        {...stroke('one').toJson(), 'seq': 2},
      ],
      'remove': [],
      'canUndo': true,
      'canRedo': false,
    });
    expect((await sync)['docId'], 'doc');
    expect(client.pendingCount, 1);
    expect(client.visibleStrokes('doc').map((s) => s.id), ['one']);
    final resend = peer.next('add_stroke');
    peer.send({
      'type': 'doc_snapshot',
      'document': {
        ..._empty,
        'revision': 2,
        'canUndo': true,
        'strokes': [
          {...stroke('other').toJson(), 'seq': 1},
          {...stroke('one').toJson(), 'seq': 2},
        ],
      },
    });
    await resend;
    peer.send({'type': 'ack', 'docId': 'doc', 'opId': opId, 'revision': 2});
    await waitFor(client, () => client.pendingCount == 0);
    expect(client.visibleStrokes('doc').map((s) => s.id), ['other', 'one']);
    expect(client.documents['doc']!.revision, 2);
  });

  test(
    'failed persistence never sends an edit or poisons the next queued save',
    () async {
      final sent = <Map<String, dynamic>>[];
      final subscription = peer.requests.stream.listen(sent.add);
      addTearDown(subscription.cancel);
      final temp = Directory('${data.path}/state.json.tmp');
      await temp.create();
      await expectLater(
        client.addStroke('doc', stroke('failed')),
        throwsA(isA<FileSystemException>()),
      );
      expect(client.pendingCount, 0);
      expect(client.visibleStrokes('doc'), isEmpty);
      await temp.delete();
      final next = peer.next('add_stroke');
      await client.addStroke('doc', stroke('saved'));
      expect((await next)['stroke']['id'], 'saved');
      expect(
        sent
            .where((m) => m['type'] == 'add_stroke')
            .map((m) => m['stroke']['id']),
        ['saved'],
      );
    },
  );

  test(
    'changed server identity stops replay without deleting offline work',
    () async {
      await client.disconnect();
      await client.addStroke('doc', stroke('offline'));
      expect(() => client.undo('doc'), throwsStateError);
      expect(() => client.redo('doc'), throwsStateError);
      peer.serverId = 'different-server';
      await expectLater(client.connect(), throwsFormatException);
      expect(client.state, ConnectionState.offline);
      expect(client.pendingCount, 1);
      expect(client.visibleStrokes('doc').single.id, 'offline');
      await client.dispose();
      client = await SyncClient.open(
        endpoint: peer.endpoint,
        token: 'test-token',
        directory: data,
        deviceName: 'Test',
      );
      expect(client.pendingCount, 1);
    },
  );

  test('presence is transient, accumulates batches, and expires', () async {
    final preview = <String, dynamic>{
      'type': 'stroke_preview',
      'docId': 'doc',
      'clientId': 'other',
      'strokeId': 'one',
      'tool': 'pen',
      'color': '#2266BBFF',
      'width': 8.0,
      'points': [
        [15.0, 21.0, 0.5],
      ],
    };
    peer.send(preview);
    peer.send({
      ...preview,
      'points': [
        [70.0, 38.0, 1.0],
      ],
    });
    peer.send({
      'type': 'cursor',
      'docId': 'doc',
      'clientId': 'other',
      'x': 70.0,
      'y': 38.0,
      'hover': true,
    });
    await waitFor(
      client,
      () =>
          client.previews.values.singleOrNull?.points.length == 2 &&
          client.cursors.isNotEmpty,
    );
    expect(client.documents['doc']!.strokes, isEmpty);
    expect(client.pendingCount, 0);
    await waitFor(client, () => client.cursors.isEmpty);
    expect(client.previews, isNotEmpty);
    await waitFor(client, () => client.previews.isEmpty);
  });

  test(
    'server fixture corpus is accepted and exposes every event to the host',
    () async {
      await client.disconnect();
      peer.serverId = 'test-server';
      final messages = (_fixtures['serverToClient'] as List)
          .cast<Map<String, dynamic>>();
      peer.documents = (messages.first['documents'] as List)
          .cast<Map<String, dynamic>>();
      await client.connect();
      for (final message in messages.skip(1)) {
        final received = client.events.firstWhere(
          (m) => m['type'] == message['type'],
        );
        peer.send(message);
        expect(await received.timeout(const Duration(seconds: 5)), message);
      }
      expect(client.documents['d1']!.revision, 2);
      expect(client.documents['d1']!.strokes, isEmpty);
      expect(client.documents.containsKey('d2'), isFalse);
      expect(client.cursors, isEmpty);
      expect(client.previews, isEmpty);
    },
  );
}
