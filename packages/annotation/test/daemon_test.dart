import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:scribbleshot_annotation/annotation.dart';
import 'package:test/test.dart';

// An independently encoded 64x32 white RGBA PNG, not output from the exporter under test.
final original = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAEAAAAAgCAYAAACinX6EAAAAVklEQVR4nO3QQREAAAiAMPuX1hh7yBJwzD43OkBrgA7QGqADtAboAK0BOkBrgA7QGqADtAboAK0BOkBrgA7QGqADtAboAK0BOkBrgA7QGqADtAboAO0AIcTh0nyvf00AAAAASUVORK5CYII=',
);
Stroke line(String id) => Stroke(
  id: id,
  tool: Brush.marker,
  color: '#E53935FF',
  width: 6,
  points: [Sample(7, 9, 1), Sample(42, 9, 1)],
);

Future<void> waitFor(SyncClient client, bool Function() condition) async {
  if (condition()) return;
  await client.changes
      .firstWhere((_) => condition())
      .timeout(const Duration(seconds: 12));
}

class Daemon {
  final Directory home;
  final int port;
  Process? process;
  Daemon(this.home, this.port);
  Uri get endpoint => Uri.parse('http://127.0.0.1:$port');
  Future<void> start() async {
    final executable = File('../../target/debug/scribbleshot').absolute;
    if (!await executable.exists())
      throw StateError(
        'Build the Rust daemon first: cargo build --workspace --locked',
      );
    process = await Process.start(
      executable.path,
      ['--port', '$port', 'serve', '--listen', '127.0.0.1'],
      environment: {'SCRIBBLESHOT_HOME': home.path},
    );
    process!.stdout.drain<void>();
    final errors = StringBuffer();
    process!.stderr.transform(utf8.decoder).listen(errors.write);
    final http = HttpClient()..connectionTimeout = const Duration(seconds: 1);
    try {
      await (() async {
        while (true) {
          try {
            final request = await http.getUrl(endpoint.resolve('/v1/health'));
            final response = await request.close();
            await response.drain<void>();
            if (response.statusCode == 200) return;
          } on SocketException {
            /* wait for listener readiness */
          }
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      })().timeout(
        const Duration(seconds: 10),
        onTimeout: () => throw StateError('Daemon did not start: $errors'),
      );
    } finally {
      http.close(force: true);
    }
  }

  Future<void> stop() async {
    process?.kill(ProcessSignal.sigkill);
    await process?.exitCode;
    process = null;
  }

  Future<SyncClient> client(Directory directory, String name) async =>
      SyncClient.open(
        endpoint: endpoint,
        token: (await File(
          '${home.path}/config/local-token',
        ).readAsString()).trim(),
        directory: directory,
        deviceName: name,
      );
}

void main() {
  late Directory root;
  late Daemon daemon;
  late SyncClient desktop, tablet;
  late Directory tabletData;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('scribbleshot-interop-');
    final reservation = await ServerSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    daemon = Daemon(Directory('${root.path}/daemon'), reservation.port);
    await reservation.close();
    await daemon.start();
    desktop = await daemon.client(Directory('${root.path}/desktop'), 'Desktop');
    tabletData = Directory('${root.path}/tablet');
    tablet = await daemon.client(tabletData, 'Tablet');
    await Future.wait([desktop.connect(), tablet.connect()]);
  });
  tearDown(() async {
    await desktop.dispose();
    await tablet.dispose();
    await daemon.stop();
    await root.delete(recursive: true);
  });

  Future<String> importImage() async {
    final json = jsonDecode(
      utf8.decode(
        await desktop.request(
          'POST',
          '/v1/docs',
          query: {'title': 'CAD & notes'},
          body: original,
        ),
      ),
    ) as Map<String, dynamic>;
    final id = json['id'] as String;
    await waitFor(tablet, () => tablet.documents.containsKey(id));
    await waitFor(desktop, () => desktop.documents.containsKey(id));
    return id;
  }

  test('Rust and Dart converge after shared history, offline restart, and ordered replay', () async {
    final id = await importImage();
    tablet.preview(id, line('first'));
    await waitFor(desktop, () => desktop.previews.isNotEmpty);
    await tablet.addStroke(id, line('first'));
    await waitFor(
      tablet,
      () => tablet.pendingCount == 0 && tablet.documents[id]!.revision == 1,
    );
    await waitFor(desktop, () => desktop.documents[id]!.revision == 1);
    expect(desktop.previews, isEmpty);
    expect(
      desktop.visibleStrokes(id).single.toJson(),
      tablet.visibleStrokes(id).single.toJson(),
    );
    desktop.undo(id);
    await waitFor(tablet, () => tablet.documents[id]!.revision == 2);
    expect(tablet.visibleStrokes(id), isEmpty);
    tablet.redo(id);
    await waitFor(desktop, () => desktop.documents[id]!.revision == 3);
    await waitFor(tablet, () => tablet.documents[id]!.revision == 3);
    final cachedImage = await tablet.image(id);
    expect(ByteData.sublistView(cachedImage).getUint32(16), 64);
    expect(ByteData.sublistView(cachedImage).getUint32(20), 32);

    await tablet.disconnect();
    await tablet.addStroke(id, line('offline'));
    await tablet.erase(id, ['first']);
    expect(tablet.pendingCount, 2);
    expect(tablet.visibleStrokes(id).map((s) => s.id), ['offline']);
    expect(() => tablet.undo(id), throwsStateError);
    await tablet.dispose();
    tablet = await daemon.client(tabletData, 'Tablet');
    expect(tablet.pendingCount, 2);
    expect(tablet.visibleStrokes(id).map((s) => s.id), ['offline']);
    expect(
      await tablet.image(id),
      cachedImage,
      reason: 'cached original is available without a WebSocket',
    );
    await desktop.addStroke(id, line('desktop-concurrent'));
    await waitFor(desktop, () => desktop.pendingCount == 0);
    await tablet.connect();
    await waitFor(
      tablet,
      () => tablet.pendingCount == 0 && tablet.documents[id]!.revision == 6,
    );
    await waitFor(desktop, () => desktop.documents[id]!.revision == 6);
    expect(tablet.visibleStrokes(id).map((s) => s.id), [
      'desktop-concurrent',
      'offline',
    ]);
    expect(
      tablet.visibleStrokes(id).map((s) => s.toJson()),
      desktop.visibleStrokes(id).map((s) => s.toJson()),
    );
    desktop.undo(id);
    await waitFor(tablet, () => tablet.documents[id]!.revision == 7);
    expect(tablet.visibleStrokes(id).map((s) => s.id), [
      'first',
      'desktop-concurrent',
      'offline',
    ]);
    final exported = await tablet.request('GET', '/v1/docs/$id/export.png');
    expect(ByteData.sublistView(exported).getUint32(16), 64);
    expect(ByteData.sublistView(exported).getUint32(20), 32);
    expect(tablet.documents.containsKey(id), isTrue);
  });

  test(
    'automatic reconnect replays edits after a real daemon process restart',
    () async {
      final id = await importImage();
      await desktop.addStroke(id, line('before'));
      await waitFor(desktop, () => desktop.pendingCount == 0);
      await waitFor(tablet, () => tablet.documents[id]!.revision == 1);
      final cachedImage = await tablet.image(id);
      await daemon.stop();
      await waitFor(tablet, () => tablet.state == ConnectionState.offline);
      expect(
        await tablet.image(id),
        cachedImage,
        reason: 'original is usable while the server is down',
      );
      await tablet.addStroke(id, line('during'));
      expect(tablet.pendingCount, 1);
      await daemon.start();
      await waitFor(
        tablet,
        () =>
            tablet.connected &&
            tablet.pendingCount == 0 &&
            tablet.documents[id]!.revision == 2,
      );
      await waitFor(
        desktop,
        () => desktop.connected && desktop.documents[id]!.revision == 2,
      );
      expect(tablet.visibleStrokes(id).map((s) => s.id), ['before', 'during']);
      expect(
        desktop.visibleStrokes(id).map((s) => s.toJson()),
        tablet.visibleStrokes(id).map((s) => s.toJson()),
      );
    },
  );
}
